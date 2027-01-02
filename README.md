# agent_protocol

What [Visor](https://github.com/AttilaTheFun/visor) and Shireworks share
about agents, and the one program both run their agents under. Visor and
Shireworks are standalone apps; this is how they interact.

- **Three gRPC services** (`protos/agent_protocol/v1`):
  - **AgentDispatcher**: the queue of agent jobs. Runners pull from it, as
    GitHub's runners pull CI jobs. Visor's server implements it, and so does
    Shireworks' server (its jobs from GitHub issues).
  - **AgentDriver**: where an agent is watched and steered. The wrapper
    dials out to it (`AGENT_DRIVER_URL`) and keeps one stream open: its
    conversation and what it is doing go up, and messages, permission
    answers, model changes and interrupts come down. It's `claude -p`
    across harnesses, over gRPC, outbound from the agent. Visor's server
    implements it.
  - **AgentWrapper**: the wrapper itself, for the runner that started it.
- **`agent-wrapper`**: normalizes Claude, Codex and the other harnesses into
  one interface, and keeps what isn't in their logs (thinking, subagents,
  tool calls under way) and the queued messages. The driver is optional:
  without one, a job runs headless.
- **`agent-network`**: a container's only network (docs/retiring-multipass.md,
  section 2). Run as the container's first process (`agent-network run --
  <command>`), it answers DNS with fake addresses and sends every TCP
  connection out by name over the relay's socket to agent-proxy, on the
  host; nothing secret is inside. Linux only (SwiftPM).
- **An agent's id** is a UUID with its dispatcher's URL (as runners reach it,
  through MultiPass), made before any session exists, and carried from
  dispatcher to runner to wrapper to driver.

```mermaid
flowchart LR
  subgraph SW["Shireworks.app"]
    SWD["Shireworks issue dispatcher"]
    SWR["Shireworks container runner"]
    SWA["agent wrapper"]
    SWR -->|pulls jobs| SWD
    SWR -->|spawns| SWA
  end
  subgraph V["Visor.app"]
    VC["Visor client"]
    VS["Visor server<br/>(dispatcher + driver)"]
    VR["Visor native runner"]
    VA["agent wrapper"]
    VC --> VS
    VR -->|pulls jobs| VS
    VR -->|spawns| VA
    VA -->|driver| VS
  end
  SWR -. "optional, configured: pulls jobs" .-> VS
  SWA -. "optional, configured: driver" .-> VS
  style SW stroke-dasharray: 6 4
  style V stroke-dasharray: 6 4
```

Dashed boxes are the apps, solid ones the parts in them, and dashed arrows
optional links, configured. MultiPass's proxying is left out: every link
out of a container, and all of an agent's outbound traffic, goes through it.

## Building

```sh
swift build                    # AgentProtocol and agent-wrapper
swift test
tools/generate.sh              # the protos' Swift, after changing a proto (needs protoc)
tools/build_static.sh out      # agent-wrapper as one static file per Linux architecture (Swift 6.4.2 or 6.4.0)
```

CI is three jobs, each on Nimbus' self-hosted runners (`ci`): single-use
containers of the one CI image every repository uses, which has Swift 6.4.2.
`pr` (the required check) and `main` build the package and its tests. A
fork's pull request reaches no runner, so it is built once a branch of this
repository carries it.

`release` runs by hand, with `version`: the tests and their proof, and the
static build. On main it then proposes a draft release, `v<version>`, with
`proof.zip`, `proof-diff.json`, `agent-wrapper-linux-arm64` and `-amd64`, and
`SHA256SUMS`; from another branch it's a trial that drafts nothing. Release
in Shireworks publishes the draft, which makes the tag; no job runs then.
Depend on a release by version:
`.package(url: "https://github.com/AttilaTheFun/agent_protocol.git", from: "0.1.0")`.

`tools/build_static.sh` builds with Swift's static Linux SDK (musl), so
`agent-wrapper-linux-arm64` and `-amd64` run in any container image, with
nothing to install. gRPC's TLS (NIOSSL's BoringSSL) is C++, so the script
links the SDK's libc++ alone (its comments say how).

The protos' Swift is generated and kept in `Sources/AgentProtocol`, so a
package that depends on this one needs no protoc. CI checks it matches.

### With Bazel and Xcode's Swift: build every package for macOS 15

Built by Bazel through rules_swift_package_manager with Xcode 27.2's Swift
(`swiftlang-6.4.2.1.9`) and `-c opt`, agent-wrapper can abort as it starts,
on its first MCP request or gRPC reconnect: exit 134, `freed pointer was not
the last allocation`.

The cause is a mixed link, not this package's code:
- rules_swift_package_manager (1.26.0) builds every package whose
  `Package.swift` names no macOS platform for macOS 10.13, SwiftPM's
  fallback, whatever `--macos_minimum_os` says. AgentProtocol is built for
  macOS 15.
- The objects then hold differently sized copies of one hidden
  specialization (`Task.sleep(for:)` on `ContinuousClock`: an async context
  of 0x70 bytes at 10.13, 0x80 at 15).
- ld picks among weak copies atom by atom, by alignment, so it can take one
  copy's code and another's async function pointer. Callers then allocate
  too small a context, and the task allocator aborts.

Until a rules_swift_package_manager release carries
[cgrindel/rules_swift_package_manager#2808](https://github.com/cgrindel/rules_swift_package_manager/pull/2808)
(merged on 14 Dec 2026, after 1.26.0: a package that declares no platform
gets the SDK's minimum, and the root module can override it), build every
package for at least macOS 15. Copy
[`docs/rules_swift_package_manager_minimum_os_floor.patch`](docs/rules_swift_package_manager_minimum_os_floor.patch)
into your repository and apply it in your root `MODULE.bazel`. It makes
rules_swift_package_manager's minimum-OS transition give every package
`max(what it declares, or the 10.13 fallback, 15.0)` on macOS, whoever
imports it:

```starlark
single_version_override(
    module_name = "rules_swift_package_manager",
    version = "1.26.0",
    patches = ["//third_party/patches:rules_swift_package_manager_minimum_os_floor.patch"],
    patch_strip = 1,
)
```

A floor is needed, not just a higher fallback:
- Some packages declare an older macOS. Isomer, for example, declares 13
  and imports SwiftProtobuf, which declares none. With only the fallback
  raised to 15, rules_swift_package_manager refuses that import.
- A floor taken from the importing target's minimum instead builds such a
  package twice, at 13 and at 15, and links both: duplicate symbols.
- So the floor is a fixed version in the patch: change `15.0` there if
  your minimum differs.

Keep `build --macos_minimum_os=15.0` in `.bazelrc`. Builds with swift.org's
Swift (rules_applecross), and SwiftPM's own builds, haven't shown it.

## agent-wrapper

```sh
AGENT_DRIVER_URL=http://127.0.0.1:7434 agent-wrapper --agent <uuid> --dispatcher <url> \
    --harness claude --cwd ~/Developer/project --title "A task" --prompt "Start here"
```

It runs the harness (Claude Code in print mode, stream JSON both ways; or
Codex's app server with `--harness codex`), sends its first prompt, and
takes later messages from its driver. It ends when the agent does.
`AGENT_WRAPPER_CLAUDE` stands in for `claude`, `AGENT_WRAPPER_CODEX` for
`codex` and `AGENT_WRAPPER_AGY` for `agy`, as the tests' stand-ins do. `agent-wrapper --version` says its
version (its release's), which its hello carries too (`WrapperHello.version`);
a release is proposed only when `WrapperVersion.current` is its version.

**Through Ori**, OpenRouter's harness: `--harness ori-claude` and
`--harness ori-codex` start the same program with the same arguments as
`ori claude -- …` and `ori codex -- …`, so it bills OpenRouter and has its
models. Both programs have to be on PATH (`AGENT_WRAPPER_ORI` stands in for
`ori`). Its key is Ori's own sign-in or `OPENROUTER_API_KEY`, and
`ORI_OPENROUTER_BASE_URL` its address for OpenRouter, both from the
wrapper's environment. The wrapper turns off its telemetry and its updates.
Conversations are in the program's own folder, as without Ori.

**Codex** runs as Visor's server ran it (CodexAppServerProcess):
`codex app-server -c features.default_mode_request_user_input=true -c
suppress_unstable_features_warning=true`, plus the MCP server "visor" as
`-c mcp_servers.visor.…` (the same `agent-wrapper mcp`, no `approve`),
speaking JSON-RPC a line on stdio:
- `initialize` (experimental API on, for its questions), then a thread at
  once: `thread/start`, or `thread/resume` of `resume_session_id`. The
  thread's id is the session's. The model goes on the thread and each
  turn, the effort on each turn. When the agent acts, the thread's
  `approvalPolicy` is `never`; when it asks, `on-request`. With `never`,
  the MCP servers the wrapper adds get `default_tools_approval_mode =
  "approve"`, as Codex in its own sandbox would refuse their tools unless
  marked read-only; those in the person's own `config.toml` stay as they
  are. Its sandbox is
  `danger-full-access` only when it acts in a container
  (`AGENT_IN_CONTAINER=1` or `VISOR_IN_CONTAINER=1`, else Docker's or
  Podman's marker), otherwise Codex's `workspace-write`. On the host the
  wrapper enables networking inside `workspace-write` for both new and
  resumed sessions. File permissions and the approval policy stay the same.
- Each message is a `turn/start`; one sent while a turn runs waits for it,
  as Claude's do. The driver's interrupt is `turn/interrupt` (sent once the
  turn has its id). A turn Codex starts itself (its goal's, a review) is
  followed as one asked for.
- Its items make the same rows and state as Claude's: the agent's message
  whole (`item/completed`) a row, its deltas `responding`; reasoning
  `thinking`; a command (`Bash: …`), a file change (`Edit: …`), an MCP
  tool, a subagent (`Agent: …`) a row of its label and a tool under way
  until its item completes; subagents in `subagents`; the last request's
  tokens and the model's window in `context_used` and `context_limit`, and
  a compaction in `context_compacted`, and while it goes on, since when
  in `compacting_since` (Claude's `status` line, Codex's
  `contextCompaction` item). A turn whose harness has written nothing for
  three minutes, with no tool under way, no compaction and nothing asked of
  the person, says since when in `quiet_since`, until its next line. A subagent's thread's lines are its
  own. An error Codex says it will retry isn't one yet.
- Its approvals (`item/commandExecution/requestApproval`,
  `item/fileChange/requestApproval`, and the older `execCommandApproval`
  and `applyPatchApproval`) go to the driver as `ApprovalRequest`s (tool
  `Bash` or `Edit`, the command or the files, the item's id as
  `tool_use_id`) through the same relay as Claude's, with the same
  deadline and resending; the answer goes back as `accept` or `decline`
  (`approved` or `denied`). Its questions (`item/tool/requestUserInput`)
  go as an `AskUserQuestion`, whose answers come back by each question's
  id. One Codex resolves itself, or whose turn ends, is withdrawn. Its other
  requests are declined.
- `/goal …`, `/compact` and `/review …` are Codex's own requests, not
  turns, as in Visor.
- Not yet for Codex: moving its conversation between computers
  (`Conversation`, `ReturnConversation` are Claude's), and anything the
  protocol has no field for (rate limits, the goal, notices).

**Antigravity** (`--harness antigravity`) is Google's `agy acp
--process-per-session --disable-telemetry`, spoken to by the Agent Client
Protocol, version 1 (ACPClient), JSON-RPC a line on stdio:
- It is Google's program unchanged. It signs in by itself (`agy login`) and
  keeps its own sign-in; the wrapper neither reads it nor changes what it
  sends. `AGENT_ANTIGRAVITY_DIR`, where set, is where it keeps its files
  (`--gemini-dir`). Signed out, a turn fails with "Please run /login".
- `session/new`, `session/resume` or `session/fork`, then a
  `session/prompt` for each message; `session/cancel` interrupts. Model and
  effort are the session's options (`session/set_config_option`).
- Its words and thoughts come in pieces and are told as whole rows; tools,
  their results and the context as for the others.
- What it asks to do goes to the driver when the agent asks, and is allowed
  once when it acts; never "always", and "cancelled" where nothing less is
  offered. It is offered neither files nor a
  terminal of the wrapper's: it uses its own.
- Not yet: side questions, a branch from the middle of a conversation,
  moving a conversation between computers, and MCP servers that need a
  token (the protocol would hand the agent the token itself; the session
  is told once which were left out).

**A session moved to a runner** comes as a job with `resume_session_id` and
`sources`. Before the harness starts, the wrapper:
- fetches the conversation's files from its driver (`AgentDriver.Conversation`)
  into Claude's folder (`$CLAUDE_CONFIG_DIR`, else `~/.claude`), keyed to the
  folder it will work in;
- clones each source under `AGENT_SOURCES_DIR` by its name and ref;
- then runs `claude --resume`.
Nothing already there is overwritten.

**A group of its own** (`AGENT_OWN_GROUP=<session>`, Linux, from 0.26.0), for a
runner whose sessions share a container: the wrapper joins a control group,
`session-<session>`, before its harness starts, so the harness and all it runs
(daemons too) share the CPUs evenly with the other sessions, and the kernel
holds them to `memoryLimit` together, files in memory (`/dev/shm`) included.
The first session moves the container's own processes into a group `main`.
Past 95 % of the limit the wrapper stops the process that holds the most, its
harness last; what the kernel ends before that is said too
(`WrapperMessage.notice`): which process, how much it held, and the limit. It
needs a writable `/sys/fs/cgroup` and no capability beyond a container's
usual ones. Where no group can be made the session runs as it would have,
and the log says why. It guards against accidents: a process of the same
user can leave its group. What a session's agent leaves running stays in the
group: it counts when the agent starts again, and is named like anything else
when it is ended. A limit set below what the session holds is held by the
wrapper's asking first, and by the kernel once the session fits in it.

**A fork or a branch** of a conversation (`AgentSpec.fork_session`, and
`fork_at` for a branch; `--fork` and `--fork-at <id>`, or `forkSession` and
`forkAt` in `AGENT_JOB`) resumes `resume_session_id` as a copy under a new
id, leaving the conversation forked from as it was: Claude's `--resume <id>
--fork-session` (with `--resume-session-at <message>` for a branch), Codex's
`thread/fork` (with `lastTurnId`). The wrapper says the copy's id as the
agent's session once the harness has it, never the one forked from.

**A session moving back** from a runner is handed back
(`DriverMessage.hand_back`): the wrapper ends the agent as a stop does,
and once its harness has ended it returns the conversation, so the turns
taken on the runner go back with it. It calls `AgentDriver.ReturnConversation`
(a client stream, the agent's token shown as on every call): a
`ReturnedConversationHeader` first (the agent, the harness, the working
directory, the harness's session id), then the files, the same set
`Conversation` brings down, from Claude's folder:
- the conversation, `projects/<key>/<session_id>.jsonl`;
- every file under the folder beside it, `projects/<key>/<session_id>/…`
  (its subagents', its tool results);
- every file under the project's memory, `projects/<key>/memory/…`.

`<key>` is the folder Claude keeps the working directory's conversations
in: its real path with every character but an ASCII letter or digit as
`-` (`/Volumes/Sessions/Claude/<agent>` is `-Volumes-Sessions-Claude-<agent>`).
When the conversation isn't there (Claude shortens a very long key), the
wrapper takes the folder under `projects/` that has `<session_id>.jsonl`.
The places are as the runner has them; the driver places the files for its
own folder, as it does the other way. Each file goes as `ConversationFile`s
of at most 1 MiB, `last` on its last piece. Only regular files go: no
symbolic link under Claude's folder is followed (one is skipped, as a
socket is), so nothing outside it is sent. The driver answers
`ReturnedConversationAck` (how many files, of which session); then the
wrapper tells the end as usual (`ended`). A harness that never said its
session id sends the header alone. A return that fails (a driver that
doesn't implement it, the network, 5 minutes without an answer) is logged
and the agent ends anyway; its conversation then stays on the runner.

The wrapper says protocol 2 in its hello (`WrapperHello.protocol`) since
it takes `hand_back`. A driver sends `hand_back` only to a wrapper that
says 2 or more; an older one is sent `stop`, and its conversation stays
where it ran. A stop is as it was: the agent ends, nothing returned.

A job with no working directory, on a
runner that sets `AGENT_SESSIONS_DIR`, works in `<dir>/Claude/<agent>`; the
wrapper refuses to start unless the agent's id is a UUID and the harness a
single folder name (no `/`, `.` or `..`, not empty), so the folder stays
under that directory. The
harness's working directory, fresh or resumed, is made (with the folders
above it) before it starts; one that can't be made fails the job, naming it.

**The driver's interrupt** stops the turn under way and keeps the harness for
the next message: Claude is sent the control request Claude Code's SDKs send
(`{"type":"control_request","request_id":"<id>","request":{"subtype":"interrupt"}}`),
answers it with a `control_response`, and ends the turn with its
`error_during_execution` result. The echo harness's turn just ends,
unanswered. A stop still ends the agent.

**Whether the agent asks before acting** is the job's:
`Job.skip_permissions`, an `optional bool`, so a job either says true,
says false, or says nothing (a dispatcher that predates the field, such
as Visor 0.59.1). A runner passes it on in `AGENT_JOB` as
`skipPermissions` (a JSON boolean) only when the job has it, true or
false, and leaves the key out when it doesn't. The wrapper:

- `skipPermissions` true: the agent acts (Claude's
  `--permission-mode bypassPermissions`);
- `skipPermissions` false: it asks, and its permission prompts go to its
  driver (`--permission-prompt-tool mcp__visor__approve`, below);
- no `skipPermissions`: it asks, as false does, unless the runner passes
  `--skip-permissions`;
- `--skip-permissions` makes any job act, whatever `AGENT_JOB` says.

What a runner does with `--skip-permissions`:

- **`skip_permissions` absent** (an old driver): keep passing
  `--skip-permissions`, as runners do today, and put no `skipPermissions`
  in `AGENT_JOB`. Its agents act, as they always have, rather than wait
  for approvals a driver that old can't serve.
- **`skip_permissions` present**: pass `--skip-permissions` only when it is
  true, and put `skipPermissions` (true or false) in `AGENT_JOB`. False,
  the agent asks its driver.

**The agent's token** (`Job.token`, minted by the dispatcher;
docs/retiring-multipass.md, section 4): a runner hands it to the wrapper
outside any environment, beside `AGENT_ID` and `AGENT_JOB`, never in
`AGENT_JOB` or on a command line, in one of two ways (agent_protocol#17):

- **`AGENT_TOKEN_FD=<n>`**: a descriptor the wrapper inherits, which it
  reads to its end and closes. The runner writes the token and closes its
  own end (the wrapper waits for the end). Standard input will do
  (`AGENT_TOKEN_FD=0`, when the runner has no other use for it): the
  wrapper reads nothing else from it, and it is /dev/null after.
- **`AGENT_TOKEN_FILE=<path>`**: a file the wrapper reads and then deletes.
  It must be a regular file of the wrapper's user that no one else can
  read (0600), or the wrapper deletes it unread and won't start (status
  2), and it should be on a tmpfs (`/run`, `/dev/shm`): one on a disk is
  taken, with a log line. Until the wrapper has read it, any process of
  that user can read it too, so make it just before the wrapper starts, in
  a folder the agents don't share.

Either way the token is the bytes given, less the white space around them
(a file's last newline). An empty `Job.token` means none: the runner hands
over nothing, and no call shows a bearer. The wrapper shows it on each call
it makes for the agent, its driver's `Connect`, `Conversation` and
`ReturnConversation` and its dispatcher's `Report`, as gRPC metadata
`authorization: Bearer <token>`, and takes a fresh one when the driver
sends it (`DriverMessage.token`), as before.

`AGENT_TOKEN` (the token in the environment, as before 0.6) is still taken
when neither is set, with a log line saying it's deprecated; 0.7 drops it.
A process's environment as it began stays readable to any process of its
user (`/proc/<pid>/environ` on Linux, `ps -E`'s `KERN_PROCARGS2` on macOS),
whatever it unsets, and the harness runs as the wrapper's user: that's why
the token left it.

The harness isn't handed it: the wrapper unsets the handover's variables
as soon as it has read them and leaves them out of the harness's
environment, its MCP server reaches the driver through the wrapper
(below), so the token is in no MCP configuration or command line of
Claude's, and:

- **On Linux** the wrapper's first act is `prctl(PR_SET_DUMPABLE, 0)`,
  before it reads the token. Its `/proc/<pid>` is then root's, and a
  process of the same user is refused `environ`, `fd`, `mem`, `maps` and
  the rest that show what it holds (EACCES) and can't ptrace it, so the
  harness can't take the token from the wrapper's descriptors or memory.
  `cmdline` and `status` stay readable, as `ps` needs (nothing secret is
  on the command line). What the wrapper starts (the
  harness, git, `agent-wrapper mcp`) is dumpable again from its exec, and
  reads its own `/proc` as before; the wrapper's own reads of
  `/proc/self` are its own. It holds against root only without
  `CAP_SYS_PTRACE` (which is refused nothing), `CAP_SYS_ADMIN` or
  `CAP_PERFMON` (either reads `environ` and `maps`): a runner whose agents
  run as root keeps those from them, as the OCI default set does. Checked
  on Linux 6.18: the harness as another process of the wrapper's user,
  and as root with the OCI set, is refused all four; as root with all
  capabilities, it isn't. `hidepid=2` on the container's `/proc`, or a
  user of the harness's own, are a defence beside it.
- **On macOS** there's no such thing; the handover is what keeps the
  token: `KERN_PROCARGS2` shows the environment the wrapper began with,
  which no longer holds it, and reading another process's memory takes the
  debugger's entitlement (`task_for_pid`) or root.

The wrapper's calls are plaintext HTTP/2 (`http://host:port`, no TLS), so
the bearer token crosses the network as written. That is fine only over
the container's own link (agent-proxy's dial-in, on the host) or the
tailnet, which encrypts it; never over any other network.

**A runner's copy of the token** is its bearer on the dispatcher's `Renew`
and `Report` for the job (`authorization: Bearer <token>`), and it expires
too (Visor's after an hour). A runner:
- starts with `Job.token`;
- on each `RenewResponse` with a non-empty `token`, holds that instead, and
  shows it on every later `Renew` and `Report` for the job;
- keeps the one it holds when `token` is empty (an older dispatcher sends
  none).

It needn't pass the fresh one to the wrapper: the wrapper's copy is
refreshed by its driver. A runner that ignores the field keeps showing
`Job.token`, which Visor accepts on `Renew` and `Report` past its `exp`
while the job is held.

**The agent's MCP server, "visor", and its approvals.** Claude is given
the driver's MCP tools (Visor's `send_message`, `read_inbox`,
`list_sessions`, …), named `mcp__visor__<tool>` as in a session on the
driver's own computer, and, when the agent asks before acting
(`skip_permissions` false), its permission prompts go to the driver:

- The wrapper listens on a Unix socket in a private folder of its own
  (`$TMPDIR/agent-mcp-XXXXXX/mcp.sock`, the folder 0700, the socket 0600,
  removed when it ends) and starts Claude with
  `--mcp-config '{"mcpServers":{"visor":{"type":"stdio","command":"<agent-wrapper>","args":["mcp"],"env":{"AGENT_MCP_SOCKET":"<socket>"}}}}'`
  (and `AGENT_MCP_SOCKET` in Claude's environment too), plus
  `--permission-prompt-tool mcp__visor__approve` when the agent asks, or
  `--permission-mode bypassPermissions` when it acts. A resumed session
  the same. Nothing secret is on a command line or in the configuration.
- `visor` is the only server the wrapper adds, and it takes none of
  Claude's own away: no `--strict-mcp-config`, `--bare` or
  `--setting-sources`, and Claude runs with the wrapper's environment
  (`HOME`, `CLAUDE_CONFIG_DIR`; less the token's handover) in the job's working
  directory. So Claude loads its user and project MCP servers as it would
  anyway, beside `visor`. In a Shireworks container that is where
  Shireworks' MCP comes from: the container's own Claude configuration,
  reaching Shireworks through the container network and agent-proxy
  (`/mcp/shireworks`). Visor's MCP comes through the wrapper (this
  server) and nothing else of the driver's computer: Visor answers it
  with its own tools, not the MCP servers that computer passes on to its
  native sessions (Logan, 2026-11-16). GitHub is no MCP server at all:
  `gh` is the plain CLI, over HTTPS through the container network and
  agent-proxy, which adds the agent account's credentials. Any other MCP
  server the container's image or a cloned repository's configuration
  (`~/.claude.json`, `.mcp.json`) names loads too: that is up to whoever
  set it up. agent-proxy adds credentials for GitHub, Visor and
  Shireworks alone, so such a server gets none from it.
- `agent-wrapper mcp` is that server: a pipe between Claude's MCP client
  (its stdin and stdout) and the wrapper's socket, nothing more.
- The wrapper relays each JSON-RPC message, verbatim, to the driver as
  `WrapperMessage.mcp` (`McpRequest`: its own `id` for the request, empty
  for a notification; the `json`; the `client`, which MCP connection), and
  writes each `DriverMessage.mcp` (`McpResponse`: the same `id`, the
  `json`) back to the connection that asked. An `McpResponse` with no id is
  the server's own message (a `notifications/tools/list_changed`, say), for
  its `client`, or for every connection when that is empty.
- `approve` is the wrapper's: it adds it to the driver's `tools/list`
  answer (when the agent asks before acting and the list lacks it), and a
  `tools/call` of `approve` (`{tool_name, input, tool_use_id}`) never
  reaches the driver as MCP: it goes up as `WrapperMessage.approval`
  (`ApprovalRequest`: `id`, `tool`, a one-line `summary`, `input_json`,
  `tool_use_id`), and the driver's `DriverMessage.approval` (`Approval`:
  `request_id`, `allow`, `reason`, `updated_input_json`) answers Claude as
  its permission prompt expects, `{"behavior":"allow","updatedInput":…}`
  (the driver's `updated_input_json`, else the input as asked) or
  `{"behavior":"deny","message":…}` (the `reason`, else "The user denied
  this."). While it waits it tells Claude so every 20 s (MCP progress),
  when Claude takes progress. Whatever happens, an approval unanswered 25
  minutes after it was asked is denied (`MCPRelay.approvalDeadline`):
  progress or not, and whether or not the driver has ever answered (one
  that hasn't is named in the reason). An approval the agent gives up on
  (or that times out) is withdrawn: `WrapperMessage.approval_withdrawn`
  with its id. An approval still waiting is sent again on each new
  connection to the driver, once a connection (the same request asked
  twice is asked once).
- A job that skips permissions has no `approve`: it isn't listed, and a
  call to it gets a JSON-RPC error (-32602) without reaching the driver.
- A message from Claude's MCP client is at most 3 MiB
  (`MCPRelay.defaultLineLimit`): each goes to the driver whole in one
  gRPC message on the `Connect` stream, and one over gRPC's 4 MiB limit
  would fail the whole stream. A longer line is discarded as it comes,
  never held whole, and answered with a JSON-RPC error (-32600, for the
  request's id when the line ends with it, else null).
- A driver that doesn't serve MCP (an older one, which answers nothing):
  an `initialize` it was sent and left unanswered for 15 s is answered by
  the wrapper (a server with `approve` alone); from then on tool calls
  get a JSON-RPC error saying the driver doesn't serve MCP, and approvals
  are denied, saying the driver can't take approvals. With no driver at
  all, the same at once. A tool call the driver leaves unanswered fails
  after 15 minutes, and one under way when the connection drops fails
  then: nothing waits without end.

**What a driver (Visor) does for this**, on `Connect`:
- Answer each `WrapperMessage.mcp` that has an `id` with a
  `DriverMessage.mcp` carrying the same `id`, whose `json` is its MCP
  server's JSON-RPC response to the request's `json` (`initialize`,
  `tools/list`, `tools/call`, `ping`, …), run for the agent's session: the
  one whose token the stream's `Connect` showed (`authorization: Bearer`).
  Take one with no `id` as a notification (`notifications/initialized`,
  `notifications/cancelled`) or the client's answer to a request of the
  server's own. Keep per-connection state by `client`. `approve` need not
  be listed (the wrapper adds it) and is never called through MCP. Visor
  lists and serves only its own tools here (`list_sessions`,
  `send_message`, `read_inbox`, …), never the MCP servers its computer
  passes on to native sessions: the agent's other servers are its
  container's.
- Answer each `WrapperMessage.approval` with a `DriverMessage.approval`
  of the same `request_id`: `allow`, and when it changes the input (an
  AskUserQuestion's answers) `updated_input_json`; or not, with a
  `reason`. De-duplicate by `id`: a waiting approval is sent again on each
  new connection (after a reconnect), so the same `id` can come more than
  once, and must be prompted and answered once (Visor does, since
  visor#438). Drop the prompt on `approval_withdrawn`.
- A driver that serves MCP is taken to answer approvals too.
- Show each `WrapperMessage.failure` to the session's user: a turn ended
  in error, not by an interrupt, in the harness's words (Claude's "Not
  logged in · Please run /login" when its sign-in has gone). The state
  ending the turn follows it.

**What a driver does to move a session back**: send `hand_back` (to a
wrapper whose hello said protocol 2 or more, else `stop`), and take its
`ReturnConversation`: the header, then each file's pieces joined by
`place` until `last`, placed for its own folder as `Conversation`'s are
for the runner's (`projects/<key>/…` under its own key for the folder the
session works in there; refusing any place outside those three, as Visor
refuses them coming down). Answer with how many files it took. The agent's
`ended` follows on `Connect`.

**What a driver does to change the model**: send `model` (to a wrapper whose
hello said protocol 3 or more). The model it runs on is in the next `state`;
one the harness refuses comes back as `model_refused`, with its reason, and
the harness runs on as it was.

Not yet: the AgentWrapper service. Its harnesses come from Visor's agent
code (visor_agent): Claude's, and Codex's (CodexAppServerProcess,
CodexOutput).

## Licence

Apache 2.0, as Visor's.
