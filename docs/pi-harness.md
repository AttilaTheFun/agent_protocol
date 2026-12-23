# pi as a harness

`agent-wrapper` runs Claude Code, Codex and the built-in echo today. This is
the design of the third one, `pi` (`@earendil-works/pi-coding-agent`, 1.4.0),
as it is added: what each place that says "codex" does, and what pi does
there instead.

Written from the code and pi's own docs at the time of the change; every
claim names its file and the function, guard or property it is about, so it
doesn't rot with the file's line numbers. pi's docs are cited by page and
section, since they move with the installed version (`pi --help` is
authoritative for the flags).

Read as a companion to the change, not as a substitute for it.

## 0. What lands here

This change is the launch, the line protocol, the client, and the branches in
`AgentCore` that drive them: a `--harness pi` job runs a turn under
`agent-wrapper`, as a Claude or Codex one does.

| Piece | Where | Here? |
|---|---|---|
| The launch: `pi --mode rpc …`, `-e` the generated extension | `HarnessLaunch.pi` | yes |
| pi's settings: the program (`AGENT_WRAPPER_PI`) | `WrapperOptions.piProgram` | yes |
| The line protocol: responses, events, dialogs | `PiLine` | yes |
| The wrapper's side of it: the commands and what their answers mean | `PiClient` | yes |
| The MCP socket, offered to pi as a stdio server | `main.swift`, `HarnessLaunch.piExtension` | yes |
| The approval gate: every tool that isn't read-only asks the driver | `HarnessLaunch.piExtension`, `PiClient`, `AgentCore` | yes |
| The per-harness branches in `AgentCore` (seven dispatch points and an intake) | `AgentCore.swift` | yes |
| Its rows, its spend and its resets | `AgentCore.takePi`, `AccountUsage.piSpent` | yes |

`AgentCore` is a file, not a directory, and has no harness seam
(`AgentCore.codex`, a `CodexClient?` property). So pi gets **a third
branch beside each of Codex's**, and no seam extraction: a seam would edit
Codex's own paths and turn an additive change into a refactor.

## 1. How a session starts

`pi --mode rpc` is one process per session, JSONL both ways on stdio
(`rpc.md` §"Start RPC mode"): the wrapper writes commands, each with an `id`;
pi answers `{"type":"response","command":…,"success":…,"data":…}` under it, and
streams the run's events beside them.

The session's id is pi's own, and `--session-id` both loads and creates one:

> `--session-id <id>` — Opens the exact project session ID or creates it if
> absent. IDs accept letters, numbers, `.`, `_`, and `-`. (`cli.md` §Sessions)

So a new session and a resumed one are **the same launch line**, which is why
`HarnessLaunch.pi` has one:

| The job | The arguments |
|---|---|
| new (`resumeSessionID` empty) | `--mode rpc --session-id <a fresh UUID>` |
| resume | `--mode rpc --session-id <resumeSessionID>` |
| fork, whole session | `--mode rpc --fork <resumeSessionID> --session-id <a fresh UUID>` |
| fork, from a point (`forkAt`) | refused at launch: a fork from a point is not driven yet (below) |

`--fork` cannot be combined with `--session`, `--continue` or `--resume`, and
"combine it with `--fork` to choose the new ID" is exactly the third row
(`cli.md` §Sessions). A UUID starts and ends with a letter or digit, so it is
a session id pi takes.

The fourth row is the one place a launch flag is not enough: `--fork` copies
the whole session, and Visor's `forkAt` is a branch from a **point** of it. pi's
rpc has that branch: `{"type":"fork","entryId":"<id>"}` forks from a previous
user message and makes the copy the session. But the process resumed the parent
to fork it, so a fork pi declines (an `entryId` that is not a user message, or
an extension's veto) would leave the agent running in that session, where
`common.proto` says the session forked from is left as it was. Until a declined
fork ends the agent, `HarnessLaunch.pi` refuses the pair before pi opens
anything, and says so (`notDriven`); the rpc client that would have written it
is not in the tree, because nothing could reach it. A whole-session fork is the
launch flag above and works.

Opened, the wrapper asks `get_state` at once: it is where the session id
(after a fork), the model and the context window come from — no turn is run
by asking.

## 2. The turn

A message is one `prompt` command (`rpc-commands.md` §prompt):

```json
{"id":"3","type":"prompt","message":"Fix the failing test"}
```

`success: true` means pi took it, not that work finished, and `data.disposition`
says what it did with it:

- `"started"` — a run begins;
- `"queued"` — pi was already running, and took it;
- `"handled"` — one of pi's own commands (an extension command) consumed it, so
  **no run begins and none will**.

The last one is the trap: waiting for a settle that cannot come leaves the
session in "sending" for good. `PiClient` tells it as `.handled`, and
`AgentCore`'s pi branch (§8) ends the turn there instead of waiting.

### The settle rule

A turn ends at `agent_settled`, not at `agent_end`:

> `agent_end` closes one low-level agent run. Automatic retry, overflow
> recovery, compaction retry, steering, or follow-up work can still continue.
> `agent_settled` means Pi has no remaining automatic work for that
> session-level run. (`json.md` §Event sequence)

`agent_settled` carries `aborted` (true when the run ended because it was
aborted), so an interrupted turn is told, not guessed. The process stays up,
and the next message carries straight on in it — nothing is respawned between
messages.

### Abort

`abort` waits for the session to become idle before answering
(`rpc-commands.md` §abort) — which is the ordering problem: an
`extension_ui_request` dialog that nobody answers holds it off for as long as
it is open (one `confirm` dialog, measured once by the author: about 80 s
unanswered and about 20 ms once cancelled).
So an abort is:

1. answer every open dialog with `{"type":"extension_ui_response","id":…,"cancelled":true}`,
2. then `{"type":"abort"}`,
3. and if the run has not settled within a grace (`piInterruptGrace`, 20 s), end
   the process: the conversation is pi's own file; a resumed session goes on
   from it. `PiClient.abort()` writes the command; the grace is `AgentCore`'s
   (`piInterruptGrace`, `piGraceExpired`).

The wrapper cannot show a dialog in the first place: a dialog is an
interactive extension's question to its user, and the wrapper's only audience
is the driver's approval path, which pi does not use (see §5). `PiClient`
therefore cancels each dialog as it arrives, with a notice the driver hears if
one is attached (a notice said while none is waits for the first that attaches),
and so does an extension's error. The wait is bounded: the newest twenty notices
are kept, and the backlog is told as **one** notice when a driver attaches, one
per line in the order they came: Visor shows one notice at a time, the newest
replacing the last, so twenty separate tells would leave only the twentieth on
screen. That is a fail-safe answer ("no"), which is what an unanswered dialog
becomes anyway.

## 3. Model and effort

Both are launch flags, and both change live.

| | Flag | Live |
|---|---|---|
| model | `--model <provider/id>` | `{"type":"set_model","provider":…,"modelId":…}` |
| effort | `--thinking <level>` | `{"type":"set_thinking_level","level":…}` |

Levels are `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`, and pi
clamps a level to what the model supports (`cli.md` §Models,
`rpc-commands.md` §set_thinking_level). `set_model` takes the provider and the
id apart, while the wrapper's `spec.model` is the `provider/id` pi itself
names a model by, so `PiClient` splits on the first `/` and says so when there
is none.

Both live is the answer to the wrapper's question: Visor
sends a model or effort change down live only where the wrapper takes it, and
restarts the agent otherwise. pi takes both over rpc without a restart, so the
wrapper never needs one for a change; a driver may still choose to (Visor's
first pi support restarts on an effort change, its own decision, not pi's
limit). What pi then thinks at is not what was asked for, it is what the model
takes: the reported level is `thinking_level_changed`'s, not the request's.

## 4. MCP

pi reaches MCP servers over **stdio or streamable HTTP** and cannot attach to a
unix socket (`mcp.md` §"MCP Servers"). The wrapper's MCP server is a subcommand
of the wrapper itself on a unix socket (`agent-wrapper mcp`, `AGENT_MCP_SOCKET`).
So the two are joined the way Codex's launch joins them: the agent is told to
run the wrapper's own `mcp` subcommand as a **stdio server**.

Codex is told over its command line (`HarnessLaunch.codex`:
`-c mcp_servers.visor.command=…`, `args=["mcp"]`, `env={AGENT_MCP_SOCKET=…}`).
pi has no such flag, so the wrapper writes a one-file extension and passes it
with `-e` (`cli.md` §Resources: "Loads an extension file … and is repeatable"):

```js
export default function (pi) {
  pi.registerMcpServer("visor", {
    command: "<the wrapper's own path>",
    args: ["mcp"],
    env: { AGENT_MCP_SOCKET: "<the socket>" },
  });
}
```

`pi.registerMcpServer(name, config)` takes an `mcpServers` entry's shape
(`extensions.md` §"MCP servers"), and registrations are not saved — which is
the point: **the user's pi configuration is never written**. `~/.pi/agent/mcp.json`
and `.pi/mcp.json` stay as they are.

- **Where the file is.** `…/T/agent-wrapper-XXXXXX/visor-mcp.js`: a new folder
  for each write (`mkdtemp`, 0700), the file 0600, beside nothing else. It is plain
  JavaScript with no `import`, so it loads wherever pi is installed and needs
  no resolution of pi's own package from a temporary folder.
- **When it is removed.** `main.swift`'s `finish` removes every folder it made
  as the wrapper ends, with the MCP socket's. A wrapper killed outright leaves it to
  the temporary folder's own cleaner; it holds a socket path and a program
  path, no secret.
- **The built-in MCP support is asked for by name.** The launch passes
  `-e builtin:mcp` before the wrapper's extension. A settings file with
  `"-builtin:mcp"` turns the built-in off, and an installed `/mcp`-owning
  extension (such as `pi-mcp-adapter`) replaces it; in both cases the
  registration above is accepted and nothing ever connects it. `-e builtin:mcp`
  loads it explicitly (`settings.md` §Built-in), and was measured to make the
  bridge spawn under a config that had `-builtin:mcp` set.
- **What it costs.** pi's own extensions and MCP servers still load beside it
  (`-e` adds, it does not replace; `-ne` is not passed). A server the user
  already configured **named `visor`** wins over this registration, and pi says
  so in `/mcp` (`extensions.md` §"MCP servers": "A server in `mcp.json` with the
  same name takes precedence"). That collision is the `-e` approach's known
  hole: it is a user's own name choice, it shows in `/mcp`, and it is not
  something the wrapper should overwrite.

## 5. Approvals

pi has no permission prompts of its own: no flag, no rpc command, and no
pre-tool setting (`cli.md` has no permission section at all). The one supported
interception point is an extension's `tool_call` handler, which may **block** a
call and hand the model a reason (`extensions.md`). The wrapper's extension
(§4) carries the gate, and the driver answers it.

- **On in manual mode only.** The launch sets `VISOR_APPROVALS=1` in pi's
  environment when the agent asks before acting (`!skipPermissions`). With the
  variable unset — an auto-mode session, `--skip-permissions` — the same file
  loads and registers no handler at all, and nothing is asked. Nothing is said
  of the gate up front either way: a manual session is told when a tool asks,
  through the approval request itself, and a job that skipped permissions is
  never asked at all.
- **Which tools ask.** The read-only builtins — `read`, `ls`, `grep`, `find` —
  never ask. `bash`, `powershell`, `edit`, `write` and every `mcp__*` tool do,
  and so would a tool a later pi adds: the list is the exceptions, not the rule,
  so an unknown tool fails closed. pi's annotations (`readOnlyHint`,
  `destructiveHint`) are "hints … not verified" (`extensions.md`), and are left
  for a second pass.
- **How it asks.** `await ctx.ui.confirm("Visor: allow <tool>?", <the command,
  file or pattern>)` — the only dialog method whose answer is exactly a
  boolean. Anything that isn't a yes blocks the call with
  `{ block: true, reason: "Denied by the user" }`, and a `ctx.ui` that throws
  blocks too: the gate fails closed. The denial reaches the model as the call's
  failed result, whose text is the reason, and the model carries on — Visor's
  existing "question answered, turn continues" shape.
- **How the driver answers.** The `confirm` arrives as an
  `extension_ui_request` (measured: after `tool_execution_start`), and with
  `VISOR_APPROVALS` on it is an approval rather than a dialog to cancel:
  `PiClient` records it and says `.approval`, `AgentCore` asks it through
  `MCPRelay` — the path Codex's approvals take — and the driver's
  `ApprovalRequest` carries the tool the title names (`Visor: allow bash?`) and
  the command as its summary. The answer writes
  `{"type":"extension_ui_response","id":…,"confirmed":true|false}`; with no
  driver, or a dialog the driver's deadline left unanswered, it is
  `{"cancelled":true}`, which `ctx.ui.confirm` reads as `false`.
- **When it is withdrawn.** The turn's end (`agent_settled`; pi resolves a
  dialog's own `timeout` itself and settles) withdraws every approval still open
  and cancels its dialog, so neither the driver's sheet nor pi waits for an
  answer that can't come. The harness's end withdraws them all.
- **The interrupt's order.** Every open dialog is cancelled **first**, then
  `abort` — measured as the only order that works (an open dialog held `abort`
  off for 80 s; cancelled first, it settled in 20 ms).
- **What still cancels.** `select`, `input` and `editor` are other extensions'
  questions: they are cancelled as they arrive, with a notice, as before.
  `notify`, `setStatus`, `setWidget`, `setTitle` and the rest are
  fire-and-forget and ignored — a measured two-turn run raised 20 of them.
- **What this is not.** Not a sandbox: the gate runs in pi's own process, and a
  call a tool makes through `ctx.executeTool` goes through the same `tool_call`
  hook (`extensions.md`), but nothing stops a later pi from adding a tool that
  bypasses it, and none of it is parity with Claude's managed policy.
  `main.swift`'s `isClaude` stays false for pi — its MCP server offers no
  `approve`, and its approvals come from the extension through the relay — and
  the socket server still listens, because the driver's messages come through
  it.

## 6. Conversation files

pi keeps its own sessions as JSONL under
`~/.pi/agent/sessions/--<path>--/<timestamp>_<session-id>.jsonl`
(`session-format.md`, "File Location"), grouped by the folder it runs in. The wrapper does not
read that file: rows come from the rpc stream (§7), so nothing here tails
pi's session JSONL.

So a resumed session resumes **from pi's own folder**, as Codex's resumes from
its thread: `main.swift` fetches and returns a conversation for Claude alone
(`ResumePreparation.fetchConversation`, called there). Moving a pi session's
file to another machine is the container stage's job, with `ConversationReturn`,
and is not in this change —
Visor refuses a returned conversation that is not Claude's
(`libraries/visor_server/Sources/ReturnedConversationIntake.swift`: its `init`
refuses a header that isn't Claude's before anything is placed, and
`Staged.place(stamp:)` checks every file whole, then places it, keeping what it
replaced under a `before-handback-<stamp>` name), and Codex is in the same
place.

## 7. Rows, thinking and usage: what the wrapper emits

Visor reads a harness's tool call by name in two places, with opposite
defaults: `DrivenRows.call(_:harness:)`
(`libraries/visor_driver/Sources/DrivenRows.swift`), whose guard is
`harness == "codex"`, takes anything else as a Claude-shaped call (a name and
its input JSON) and splits the codex label on its first colon;
`DrivenProcess.shown(_:)` (`libraries/visor_driver/Sources/DrivenProcess.swift`)
takes anything that is not `"claude"`, `"echo"` or empty as the wrapper's own
label. Unanswered, a pi session would land on Claude's side at one and on
Codex's at the other.

pi's rows are the wrapper's own, from the rpc stream:

| The row | From | Shown as |
|---|---|---|
| a tool call | `tool_execution_start` (`toolCallId`, `toolName`, `args`) | name, label (`"Bash: swift test"`), and the args as JSON — Claude's shape |
| its result | `tool_execution_end` (`toolCallId`, `result`, `isError`) | a `tool_result` row, its `content` joined: words, and pictures by reference |
| thinking | `message_update`'s `thinking_start` | the state's thinking, as Claude's `--include-partial-messages` gives it |
| the words | `message_update`'s `text_delta` | the assistant row's text |
| usage | the assistant's `message_end`, its `message.usage` (pi ends the user's message too, which has none), and `get_state`'s `model.contextWindow`, carried as `PiClient.Event.contextWindow` | the context's tokens and its window, and the session's spend: the message's input (its cache reads and writes counted as sent), the cache's share, the output and pi's `cost.total`, summed |
| compaction | `compaction_end`'s `result.tokensBefore` / `estimatedTokensAfter` | the state's compacted reading |

That is the same shape as Codex's rows (`AgentCore.takeCodex`;
`CodexLine.parse`, its `item/completed` case), which is why a pi
session needs no new reading in Visor: a tool call that is not `"codex"` is
taken as Claude-shaped, correctly, and the hello's harness name `pi` makes
Visor use the wrapper's own label.

Thinking, usage and the model come as pi's events say them; a line `PiLine`
does not know means nothing, because pi adds events over time and an unknown
one is not a failure.

## 8. The `AgentCore` surface

The rows below are pi's counterpart at each `AgentCore` dispatch point, one
intake and three resets, beside Codex's and written as a third branch of each.

| `AgentCore` | Codex | pi |
|---|---|---|
| `start()` | builds `CodexClient`, writes `open` (`initialize`, thread start/resume/fork) | builds `PiClient`, writes `open` (`get_state`); a fork from a point is refused at launch, so no `fork` is written |
| `send`, its own commands | `CodexCommand` → `thread/goal/*`, `thread/compact/start`, `review/start` | `compact` for `/compact`; the others are notices, as Codex's `showGoal` already is |
| `askSide` | an ephemeral copy of the thread, a turn there (`thread/fork`) | `fork` becomes the session, so a side question would be `clone`, the turn, then `switch_session` back: not written, answered with why (§9) |
| `changeModel` | both on the next `turn/start`, told at once | `set_model` (provider and id) and `set_thinking_level`, both live |
| `interrupt` | `turn/interrupt`, once the turn has its id | `abort` (no dialog outlives its arrival); a grace, then the harness ends |
| `begin` | `turn/start` on the thread | `prompt`, held until pi is free if it is not |
| `take`, the line intake | `takeCodex` | `takePi`, beside it |
| `takeCodex` / `takePi`, the intake | `CodexLine.read` → `CodexClient.take` → rows and states | `PiLine.read` → `PiClient.take` → the same rows and states |
| `begin`, `endTurn`, `told`: the resets | a run's state, the rows' bookkeeping, the pending asks withdrawn at the end | the same, one client deeper: `PiClient`'s requests, its message's words, the dialogs (none outlive their arrival) |

A side question is the one place pi is weaker than Codex, and it is honest
about it. pi's rpc has no ephemeral copy of a session, but it does have the two
commands one would be built from: `clone` duplicates the active branch into a
new session (`rpc-commands.md` §clone), and `switch_session` loads another
session file (`rpc-commands.md` §switch_session), the file `get_state` names as
`sessionFile` (its §get_state)
being the original. So a side question is clone, ask, switch back — and this
change writes none of it, so the answer says so in words rather than changing
what the user's session is: the asker's question reads back with the reason, not
with a red mark.

## 9. What this change does not do

- **A fork from a point** (§1): the rpc `fork` is not written at all:
  `HarnessLaunch.pi` refuses a job that asks for one, because a fork pi
  declines would leave the agent in the session it was meant to copy.
- **A side question** (§8): `clone` and `switch_session` are named there and
  not written: one asked of a pi session is answered with why.
- **A moved conversation** (`main.swift`'s `ResumePreparation.fetchConversation`,
  `ResumePreparation.claudeFolder()`, `ConversationReturn.send`): pi resumes
  from its own folder, and these are Claude's alone today, as they are for
  Codex.
- **pi's program from Visor**: `AGENT_WRAPPER_PI` is read here; Visor names it
  in its own change, after this one is released.
- **A real pi run**: the stand-in (`Tests/FakePi`) plays rpc exchanges written
  from pi's docs, not recorded from a run, so a misreading shared by the parser
  and the scripts would pass both. `Tests/AgentWrapperTests/RealPiTests.swift`
  starts the installed `pi` for real, and gates itself on `REAL_PI=1` (it
  spends a model turn and needs a logged-in pi), so CI runs the stand-in only;
  the real one is also run by hand, in a container and against a real Visor,
  before the change is proposed.
