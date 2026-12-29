// agent-wrapper: one agent under its harness (Claude Code, Codex's app
// server, or the built-in echo), and, when AGENT_DRIVER_URL is set, its line to that driver. It
// reports to its dispatcher (AGENT_DISPATCHER_URL) that the job started,
// then completed or failed, and ends when the agent does: 0 when it
// reported, else 1, so its runner releases the job. WrapperOptions has
// the arguments and environment.
//
// `agent-wrapper mcp` is the agent's MCP server "visor", as Claude starts
// it (its --mcp-config): a pipe to the wrapper that started Claude, at
// AGENT_MCP_SOCKET (MCPStdio). `agent-wrapper --version` (or `-V`) says its
// version (WrapperVersion).

import AgentWrapper
import Foundation

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "mcp" {
    exit(MCPStdio.run(environment: ProcessInfo.processInfo.environment))
}
// Its version, and nothing else.
if CommandLine.arguments.count == 2, ["--version", "-V"].contains(CommandLine.arguments[1]) {
    print("agent-wrapper \(WrapperVersion.current)")
    exit(0)
}

let log: @Sendable (String) -> Void = { FileHandle.standardError.write(Data("agent-wrapper: \($0)\n".utf8)) }
// Undumpable first (Linux), before the agent's token is read: the harness,
// as the same user, is refused /proc/<wrapper>'s environ, fd and mem
// (TokenHandover).
if let why = TokenHandover.protectProcess() { log("not undumpable: \(why)") }
// A write to a connection whose reader has gone fails, rather than ending us.
signal(SIGPIPE, SIG_IGN)

let options: WrapperOptions
do {
    options = try WrapperOptions(arguments: Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
} catch {
    log("\(error)\n\n\(WrapperOptions.usage)")
    exit(2)
}
// The agent's token, from its descriptor or file (TokenHandover), or the
// deprecated AGENT_TOKEN: shown on each call made for it. The handover's
// variables are unset here at once so no child inherits them.
let token: AgentToken
do {
    token = AgentToken(try TokenHandover.take(options, log: log))
} catch {
    log("\(error)")
    exit(2)
}
AgentToken.removeFromEnvironment()
let reports = options.dispatcherURL.flatMap {
    DispatcherReports(url: $0, agent: options.agent, runner: options.runner ?? ProcessInfo.processInfo.hostName, token: token)
}

// Claude or Codex, started by Ori or not.
let harness = HarnessLaunch.family(of: options.spec.harness).name

// A group of the session's own, before anything is started in it. Without
// one the session runs as it would have.
var group: SessionGroup?
if let session = options.ownGroup {
    do {
        group = try SessionGroup.join(session, limit: options.spec.memoryLimit)
    } catch {
        log("\(error)")
    }
}

// A session moved here: its conversation and its repositories first (a
// conversation only for Claude: Codex's isn't moved yet, so it resumes the
// thread its own folder has).
if !options.spec.resumeSessionID.isEmpty {
    do {
        if !options.spec.workingDirectory.isEmpty {
            try FileManager.default.createDirectory(atPath: options.spec.workingDirectory, withIntermediateDirectories: true)
        }
        if let url = options.driverURL, harness == "claude" {
            let written = try await ResumePreparation.fetchConversation(
                driverURL: url, agent: options.agent, workingDirectory: options.spec.workingDirectory,
                harness: harness, token: token, into: ResumePreparation.claudeFolder())
            log("resuming \(options.spec.resumeSessionID): \(written) of its conversation's files written")
        }
        if let directory = options.sourcesDirectory, !options.sources.isEmpty {
            let cloned = try ResumePreparation.clone(options.sources, into: directory)
            log("resuming: \(cloned.count) of \(options.sources.count) repositories cloned")
        }
    } catch {
        log("the session can't be resumed: \(error)")
        try? await reports?.failed(reason: "the session can't be resumed: \(error)")
        exit(1)
    }
}

// The agent's MCP server, "visor": its messages relayed to the driver,
// its permission prompts asked of it (MCPRelay), for Claude and Codex.
// Codex asks for permission over its app server, not with `approve`, so
// its server offers no `approve`; its approvals go through the relay all
// the same (AgentCore).
let isClaude = harness == "claude"
let relay = MCPRelay(hasDriver: options.driverURL != nil, asksPermission: isClaude && !options.spec.skipPermissions, log: log)
let mcpServer: MCPSocketServer? = {
    guard isClaude || harness == "codex" else { return nil }
    do {
        return try MCPSocketServer(relay: relay)
    } catch {
        log("the agent's MCP server can't listen, so it has none: \(error)")
        return nil
    }
}()

/// Ended: the MCP socket's folder gone first.
func finish(_ status: Int32) -> Never {
    mcpServer?.close()
    exit(status)
}

let core: AgentCore
do {
    let mcp = mcpServer.map { HarnessLaunch.MCP(command: HarnessLaunch.ownPath(), socket: $0.path) }
    let launch = try HarnessLaunch.for(options.spec, claudeProgram: options.claudeProgram, codexProgram: options.codexProgram,
                                       oriProgram: options.oriProgram, antigravityProgram: options.antigravityProgram, mcp: mcp)
    core = AgentCore(agent: options.agent, spec: options.spec, launch: launch, approvals: relay, group: group, log: log)
    try await core.start()
} catch {
    log("the harness can't start: \(error)")
    try? await reports?.failed(reason: "the harness can't start: \(error)")
    finish(1)
}
log("agent \(options.agent.uuid) started (\(options.spec.harness))")

// Ended by TERM or INT: the agent first.
let signals = [SIGTERM, SIGINT].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { Task { await core.stop() } }
    source.resume()
    return source
}

var driverLink: DriverLink?
if let url = options.driverURL {
    guard let link = DriverLink(url: url, core: core, hostName: ProcessInfo.processInfo.hostName, token: token, relay: relay, log: log) else {
        log("AGENT_DRIVER_URL isn't http://host:port or unix:///path: \(url)")
        finish(2)
    }
    Task { await link.run() }
    driverLink = link
    log("driver \(link.address)")
}

// Started, once the harness has a session.
if let reports {
    Task {
        for _ in 0..<600 {
            let session = await core.sessionID
            if !session.isEmpty {
                do { try await reports.started(session: session) } catch { log("the dispatcher didn't take Started: \(error)") }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

let why = await core.ended()
for source in signals { source.cancel() }
log("agent ended: \(why)")
await driverLink?.endTold(within: .seconds(3))
guard let reports else { finish(0) }
let last = await core.entries.last { $0.role == .assistant && !$0.text.isEmpty }?.text ?? ""
do {
    if why == "the harness ended" || why.hasPrefix("stopped") {
        try await reports.completed(summary: String(last.prefix(500)))
    } else {
        try await reports.failed(reason: why)
    }
    finish(0)
} catch {
    log("the dispatcher didn't take the job's end: \(error)")
    finish(1)
}
