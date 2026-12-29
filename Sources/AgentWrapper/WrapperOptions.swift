import AgentProtocol
import Foundation

/// What the wrapper is told to run. As a runner starts it, from the
/// environment (Shireworks' contract, 12 Nov 2026):
///
/// - `AGENT_ID`: `<uuid>@<dispatcher URL>`;
/// - `AGENT_JOB`: the job as JSON, `{agent, dispatcherURL, title, prompt,
///   sourceURL, repository, ref, harness?, model?, effort?, labels,
///   workingDirectory?, driverURL?, resumeSessionID?, forkSession?, forkAt?,
///   sources?, skipPermissions?, memoryLimit?, mcpServers?}`, `mcpServers`
///   the job's further MCP servers by name, each its entry as a JSON object
///   (AgentSpec.mcp_servers; from 0.18.0), `forkSession` (a bool) and
///   `forkAt` a fork or branch of `resumeSessionID` (AgentSpec.fork_session,
///   fork_at), `memoryLimit` the memory guard's
///   limit in bytes (AgentSpec.memory_limit; absent or 0, none), where `sources` is `[{repository, ref, name}]` and
///   `skipPermissions` is Job.skip_permissions, there only when the job has
///   it (it has presence): true, the agent acts without asking; false, it
///   asks (its approvals go to its driver); absent (a dispatcher that
///   predates the field), it asks unless `--skip-permissions` is passed;
/// - `AGENT_DISPATCHER_URL`: whom it reports Started, Completed and Failed to;
/// - `AGENT_DRIVER_URL`: the driver it dials, if any;
/// - `AGENT_RUNNER`: the runner's name;
/// - `AGENT_SESSIONS_DIR`: where the runner keeps sessions; a job with no
///   working directory works in `<dir>/Claude/<agent>` there (refused
///   unless the agent's id is a UUID and its harness one folder's name);
/// - `AGENT_SOURCES_DIR`: where a resumed session's `sources` are cloned;
/// - `AGENT_OWN_GROUP`: the session's id (letters, digits, hyphens), where
///   sessions share a container: the agent and what it runs get a control
///   group of that name (SessionGroup), its share of the CPUs and
///   `memoryLimit` held by the kernel; from 0.26.0;
/// - `AGENT_TOKEN_FD` or `AGENT_TOKEN_FILE`: how the agent's token
///   (Job.token) is handed over, if its job had one: a descriptor the
///   wrapper inherits and reads to its end, or a 0600 file (on a tmpfs)
///   it reads and deletes (TokenHandover). Shown to its driver and
///   dispatcher (AgentToken). Neither, or an empty token: there is none,
///   and no call shows a bearer. Never in AGENT_JOB, a flag or a harness's
///   environment;
/// - `AGENT_TOKEN`: the token in the environment, as before 0.6:
///   deprecated (the wrapper logs that it came so), taken when neither of
///   those is set, and gone in 0.7. The process's environment as it began
///   keeps it (/proc/<wrapper>/environ, `ps -E`) whatever the wrapper
///   unsets (agent_protocol#17).
///
/// By hand, the same as flags. `--skip-permissions` makes the agent act
/// without asking whatever the job says: a runner passes it when the job
/// has no `skipPermissions` (as runners always have) or it is true.
///
///     agent-wrapper --agent <uuid> --dispatcher <url> [--harness claude|codex|ori-claude|ori-codex|antigravity|echo] [--model m] [--effort e]
///                   [--cwd dir] [--title t] [--prompt text] [--resume id] [--skip-permissions] [--label key=value]…
///
/// AGENT_WRAPPER_CLAUDE stands in for `claude`, AGENT_WRAPPER_CODEX for
/// `codex`, AGENT_WRAPPER_ORI for `ori`, AGENT_WRAPPER_AGY for `agy`.
public struct WrapperOptions: Sendable, Equatable {
    public var agent = AgentProtocol_V1_AgentID()
    public var spec = AgentProtocol_V1_AgentSpec()
    public var driverURL: String?
    public var dispatcherURL: String?
    public var runner: String?
    public var claudeProgram: String?
    public var codexProgram: String?
    public var oriProgram: String?
    /// Where `agy` (Antigravity's CLI) is.
    public var antigravityProgram: String?
    /// The session's id for a control group of its own (AGENT_OWN_GROUP), if it's to have one.
    public var ownGroup: String?
    /// A resumed session's repositories (AGENT_JOB's `sources`), cloned
    /// under `sourcesDirectory` before it starts.
    public var sources: [AgentProtocol_V1_Source] = []
    /// Where the runner keeps sources (AGENT_SOURCES_DIR: /Volumes/Sources).
    public var sourcesDirectory: String?
    /// The agent's token in the environment (AGENT_TOKEN, deprecated), if
    /// any: nil when AGENT_TOKEN is unset or empty.
    public var token: String?
    /// The descriptor the token comes on (AGENT_TOKEN_FD), if any.
    public var tokenDescriptor: Int32?
    /// The file the token comes in (AGENT_TOKEN_FILE), if any.
    public var tokenFile: String?

    public enum Problem: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case unknown(String)
        case bad(String)

        public var description: String {
            switch self {
            case .missing(let what): "\(what) is needed"
            case .unknown(let what): "\(what)?"
            case .bad(let what): what
            }
        }
    }

    public static let usage = """
        Usage: agent-wrapper --agent <uuid> --dispatcher <url> [--harness claude|codex|ori-claude|ori-codex|antigravity|echo] [--model m] [--effort e]
                             [--cwd dir] [--title t] [--prompt text] [--resume id] [--skip-permissions] [--label key=value]…
        Or, as a runner starts it: AGENT_ID=<uuid>@<url> AGENT_JOB=<json> [AGENT_DISPATCHER_URL] [AGENT_DRIVER_URL] [AGENT_RUNNER] [AGENT_TOKEN_FD | AGENT_TOKEN_FILE].
        """

    public init(arguments: [String], environment: [String: String]) throws(Problem) {
        spec.harness = "claude"
        if let id = environment["AGENT_ID"], !id.isEmpty {
            guard let at = id.firstIndex(of: "@") else { throw .bad("AGENT_ID is <uuid>@<dispatcher URL>") }
            agent.uuid = String(id[..<at])
            agent.dispatcherURL = String(id[id.index(after: at)...])
        }
        if let job = environment["AGENT_JOB"], !job.isEmpty { try take(job: job) }
        try take(arguments: arguments)
        guard !agent.uuid.isEmpty else { throw .missing("--agent or AGENT_ID") }
        guard !agent.dispatcherURL.isEmpty else { throw .missing("--dispatcher or AGENT_ID") }
        driverURL = Self.given(environment["AGENT_DRIVER_URL"]) ?? driverURL
        dispatcherURL = Self.given(environment["AGENT_DISPATCHER_URL"])
        runner = Self.given(environment["AGENT_RUNNER"])
        claudeProgram = Self.given(environment["AGENT_WRAPPER_CLAUDE"])
        codexProgram = Self.given(environment["AGENT_WRAPPER_CODEX"])
        oriProgram = Self.given(environment["AGENT_WRAPPER_ORI"])
        antigravityProgram = Self.given(environment["AGENT_WRAPPER_AGY"])
        sourcesDirectory = Self.given(environment["AGENT_SOURCES_DIR"])
        ownGroup = Self.given(environment["AGENT_OWN_GROUP"])
        token = Self.given(environment["AGENT_TOKEN"])
        tokenFile = Self.given(environment["AGENT_TOKEN_FILE"])
        if let fd = Self.given(environment["AGENT_TOKEN_FD"]) {
            guard let number = Int32(fd), number >= 0 else { throw .bad("AGENT_TOKEN_FD is a descriptor's number") }
            tokenDescriptor = number
        }
        if tokenDescriptor != nil, tokenFile != nil { throw .bad("AGENT_TOKEN_FD and AGENT_TOKEN_FILE each hand over the token: set one") }
        // A session with no folder named, where the runner keeps sessions
        // (AGENT_SESSIONS_DIR: /Volumes/Sessions): a folder of its own
        // there, <dir>/Claude/<id>, as Visor's SessionFolders gives one.
        // Its id and harness name it, so each must be one folder's name:
        // the id a UUID, the harness no path (a "/", "..", or nothing),
        // else the folder could be anywhere.
        if spec.workingDirectory.isEmpty, let sessions = Self.given(environment["AGENT_SESSIONS_DIR"]) {
            try Self.checkFolderParts(agent: agent.uuid, harness: spec.harness)
            spec.workingDirectory = "\(sessions)/\(Self.folderName(of: spec.harness))/\(agent.uuid)"
        }
    }

    /// The agent's id and harness, before they name its folder under
    /// AGENT_SESSIONS_DIR: refused unless the id is a UUID and the harness
    /// a single path component.
    static func checkFolderParts(agent uuid: String, harness: String) throws(Problem) {
        guard UUID(uuidString: uuid) != nil else {
            throw .bad("the agent's id \"\(uuid)\" isn't a UUID, so it can't name its folder under AGENT_SESSIONS_DIR")
        }
        guard !harness.isEmpty, harness != ".", harness != "..", !harness.contains("/"), !harness.contains("\0") else {
            throw .bad("the harness \"\(harness)\" isn't a single folder name (no \"/\", \".\" or \"..\", not empty), so it can't name its folder under AGENT_SESSIONS_DIR")
        }
    }

    /// A harness's part of a session's folder: Claude, Codex (Ori's too).
    static func folderName(of harness: String) -> String {
        let name = HarnessLaunch.family(of: harness).name
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// AGENT_JOB's `skipPermissions`: true or false when the job has it (a
    /// JSON boolean, as JSONSerialization gives it), nil when it doesn't.
    /// Anything else is taken as absent.
    static func skipsPermissions(_ value: Any?) -> Bool? {
        value as? Bool
    }

    private static func given(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// The job's JSON (AGENT_JOB).
    private mutating func take(job: String) throws(Problem) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(job.utf8))) as? [String: Any] else {
            throw .bad("AGENT_JOB isn't a JSON object")
        }
        func string(_ key: String) -> String { object[key] as? String ?? "" }
        if !string("agent").isEmpty { agent.uuid = string("agent") }
        if !string("dispatcherURL").isEmpty { agent.dispatcherURL = string("dispatcherURL") }
        if !string("harness").isEmpty { spec.harness = string("harness") }
        spec.title = string("title")
        spec.prompt = string("prompt")
        spec.model = string("model")
        spec.effort = string("effort")
        spec.workingDirectory = string("workingDirectory")
        for (key, value) in [("sourceURL", string("sourceURL")), ("repository", string("repository")), ("ref", string("ref"))] where !value.isEmpty {
            spec.labels[key] = value
        }
        for label in object["labels"] as? [String] ?? [] { spec.labels[label] = "" }
        if !string("driverURL").isEmpty { driverURL = string("driverURL") }
        if !string("resumeSessionID").isEmpty { spec.resumeSessionID = string("resumeSessionID") }
        // A fork of it (AgentSpec.fork_session), from a point of it for a branch.
        if object["forkSession"] as? Bool == true { spec.forkSession = true }
        if !string("forkAt").isEmpty { spec.forkAt = string("forkAt") }
        // The memory guard's limit, in bytes (AgentSpec.memory_limit).
        if let limit = object["memoryLimit"] as? NSNumber, limit.int64Value > 0 { spec.memoryLimit = UInt64(limit.int64Value) }
        // Job.skip_permissions: true acts, false asks; absent asks too,
        // unless `--skip-permissions` (read after, an override) says act.
        spec.skipPermissions = Self.skipsPermissions(object["skipPermissions"]) ?? false
        // AgentSpec.mcp_servers: each entry an object, kept as its JSON.
        for (name, entry) in object["mcpServers"] as? [String: Any] ?? [:] {
            guard entry is [String: Any], let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else {
                continue
            }
            spec.mcpServers[name] = String(decoding: data, as: UTF8.self)
        }
        for source in object["sources"] as? [[String: Any]] ?? [] {
            sources.append(.with {
                $0.repository = source["repository"] as? String ?? ""
                $0.ref = source["ref"] as? String ?? ""
                $0.name = source["name"] as? String ?? ""
            })
        }
    }

    private mutating func take(arguments: [String]) throws(Problem) {
        var rest = arguments[...]
        func value(_ flag: String) throws(Problem) -> String {
            guard let next = rest.popFirst() else { throw .missing("a value for \(flag)") }
            return next
        }
        while let flag = rest.popFirst() {
            switch flag {
            case "--agent": agent.uuid = try value(flag)
            case "--dispatcher": agent.dispatcherURL = try value(flag)
            case "--harness": spec.harness = try value(flag)
            case "--model": spec.model = try value(flag)
            case "--effort": spec.effort = try value(flag)
            case "--cwd": spec.workingDirectory = try value(flag)
            case "--title": spec.title = try value(flag)
            case "--prompt": spec.prompt = try value(flag)
            case "--resume": spec.resumeSessionID = try value(flag)
            case "--fork": spec.forkSession = true
            case "--fork-at": spec.forkAt = try value(flag)
            case "--skip-permissions": spec.skipPermissions = true
            case "--label":
                let pair = try value(flag)
                guard let equals = pair.firstIndex(of: "=") else { throw .bad("--label takes key=value") }
                spec.labels[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
            default: throw .unknown(flag)
            }
        }
    }
}
