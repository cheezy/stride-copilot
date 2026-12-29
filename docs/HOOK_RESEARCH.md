# Copilot Hook Research — Skill-Gate Portability

Research target: decide whether stride 1.10.0's PreToolUse(Skill) gate
(`stride-skill-gate.sh` + matcher `"Skill"`) ports to GitHub Copilot CLI.

## Sources consulted

- GitHub Copilot CLI hook configuration reference: <https://docs.github.com/en/copilot/reference/hooks-configuration>
- Using hooks with Copilot CLI (how-to): <https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/use-hooks>
- Copilot CLI hooks tutorial (deny example): <https://docs.github.com/en/copilot/tutorials/copilot-cli-hooks>
- Adding agent skills for Copilot CLI: <https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-skills>
- Copilot agent plugins (VS Code): <https://code.visualstudio.com/docs/copilot/customization/agent-plugins>
- copilot-cli release notes: <https://github.com/github/copilot-cli/releases>
- Local: `stride-copilot/hooks/hooks.json`, `stride-copilot/hooks/stride-hook.sh`
- Reference: `stride/hooks/hooks.json`, `stride/hooks/stride-skill-gate.sh` (the gate this task is evaluating)

## Findings

### 1. Hook events Copilot CLI supports

Per the hooks-configuration reference, Copilot CLI exposes six lifecycle hooks:

- `sessionStart`
- `sessionEnd`
- `userPromptSubmitted`
- `preToolUse`
- `postToolUse`
- `errorOccurred`

There is **no** dedicated "skill activated" / "before skill" event. Skills are
either auto-selected by the agent based on description matching or invoked
explicitly via `/skill-name` slash commands; in both cases what subsequently
fires `preToolUse` is the agent's underlying tool calls (bash, edit, view,
create…), not the skill activation itself.

### 2. `matcher` support and tool-name vocabulary

- VS Code's Copilot integration parses Claude Code's `hooks.json` format for
  compatibility but **currently ignores `matcher` values** — every PreToolUse
  hook fires on every PreToolUse event regardless of matcher.
- The Copilot CLI **honors `matcher`** as of release v1.0.36
  ("Fixed an issue where preToolUse.matcher was ignored. After upgrade, hooks
  with matcher run only for tool names that fully match the regex.").
- Documented tool names that appear in Copilot CLI hook payloads:
  - `bash`
  - `edit`
  - `view`
  - `create`
  - MCP server tools (names defined by each MCP server)
- **No documented `Skill` / `skill` / `ActivateSkill` tool name** appears in
  Copilot CLI's hook payloads. Skill activation is not modeled as a tool call,
  so a matcher of `"Skill"` (or any equivalent) has no event to bind to.

### 3. Hook stdin JSON shape

`preToolUse` input fields documented for Copilot CLI:

- `toolName` — string, e.g. `"bash"`, `"edit"`
- `toolArgs` — JSON-encoded **string** of the tool's arguments
- `timestamp` — Unix milliseconds
- `cwd` — current working directory

Compare to Claude Code's `tool_input` object containing the literal arguments
(e.g. `tool_input.skill` for the Skill tool). The shapes differ in field
casing (camelCase vs snake_case) and arg encoding (string vs object), so even
if a "Skill" tool name existed, the gate's argument-extraction logic
(`jq -r '.tool_input.skill'`) would not work unmodified.

### 4. Block / deny semantics

Copilot CLI hooks block by writing JSON on stdout:

```json
{"permissionDecision": "deny", "permissionDecisionReason": "..."}
```

Currently, only `"deny"` is processed (the docs note `"allow"` and `"ask"`
are reserved but not yet honored). Exit-code semantics are not documented as
an alternative blocking signal — the canonical path is the stdout JSON.

> **CORRECTION (2026-09-10, W2182).** The sentence immediately above is out of
> date, and the record is corrected here rather than rewritten so the earlier
> reasoning stays readable. Re-checked against the live hooks-configuration
> documentation on that date:
>
> * **Exit `2` IS a deny** for `preToolUse` and `permissionRequest` —
>   "For `permissionRequest` and `preToolUse`, exit `2` is treated as a deny".
>   Any other non-zero also denies, with an error surfaced. So this port's own
>   `exit 2` on the pre phase was correct, not a Claude Code leftover.
> * **Timeouts fail OPEN** on every event, `preToolUse` included.
> * The deny keys are **top-level**, not nested under `hookSpecificOutput`.
> * The event is accepted as `preToolUse` **or** `PreToolUse`.
> * stdin carries `toolName`/`toolArgs`, or the VS Code-compatible
>   `tool_name`/`tool_input`.
>
> The W2182 guard therefore emits **both** channels — the stdout document and
> `exit 2` — so a runtime honouring either one refuses.
>
> **Still unsettled, and it matters:** `github/copilot-cli#3874` (opened
> 2026-06-20, still open, no maintainer response) reports `preToolUse` denial
> not working *at all* — exit 2, `permissionDecision: deny` and
> `behavior: deny` each ran the tool anyway, reported against Copilot Chat
> Extension v1.0.65 (possibly a different surface from the CLI). Until a live
> session settles it, treat the guard's efficacy as UNVERIFIED on this runtime,
> exactly as the Stop gate's registration is treated above. The paragraph below
> about the two contracts not being interchangeable remains correct in
> substance: the *documents* differ per event even though exit 2 works on both.

This contrasts with Claude Code's PreToolUse contract, which the gate uses:
**exit 2 + structured JSON on stdout** to block. The two contracts are not
interchangeable; a port would have to switch from `exit 2` to writing the
`permissionDecision: deny` JSON and `exit 0`.

## Decision

**PATH B: gate is NOT portable.**

Three independent reasons, any one of which is sufficient:

1. **No skill-invocation tool event exists in Copilot CLI.** Skills are
   activated via slash command or description match; the resulting
   `preToolUse` events fire on the underlying tools (bash, edit, etc.), not on
   skill activation. There is no event the gate can intercept to enforce
   "block direct sub-skill calls."
2. **No `Skill` tool name in the documented Copilot CLI tool vocabulary.**
   Even if matcher filtering is now honored in the CLI, there is no tool name
   to match against.
3. **Hook contract differs.** Copilot CLI uses stdout `permissionDecision`
   JSON for denial, not Claude Code's exit-2 convention. A direct script port
   would require rewriting the block path, but reasons 1 and 2 mean there is
   no event to block in the first place.

## What stays in effect on Copilot

Layers 2 and 3 of the three-layer defense from stride 1.10.0 are independent
of the runtime and remain enforceable on Copilot:

- **Layer 2 — description reframing (W293 in this goal):** Sub-skill
  `description:` fields begin with
  "INTERNAL — invoked only by stride:stride-workflow. Do NOT invoke from a
  user prompt." Copilot's auto-activation matcher reads description text, so
  the INTERNAL marker plus removal of user-intent verbs steers the matcher
  toward `stride-workflow` for user prompts.
- **Layer 3 — `## STOP — orchestrator check` preamble (W292 in this goal):**
  First H2 of every sub-skill body tells the agent to back out and invoke
  `stride:stride-workflow` instead. Free, prose-only, requires no runtime
  hook support.

## Implication for downstream tasks

The follow-on tasks in goal G1825 that proposed implementing/registering a
Copilot port of `stride-skill-gate.sh` should be **skipped** (or repurposed as
documentation tasks). The CHANGELOG for the next stride-copilot release
should explicitly state that Layer 1 (the runtime gate) is not available on
Copilot CLI today, and that enforcement relies on Layers 2 and 3. If Copilot
CLI later adds either a skill-activation event or a documented "Skill" tool
name, this decision should be revisited.

---

# Addendum (W2148): the `agentStop` contract and the registration shape

Scope note: everything above this line is the **skill-gate** research, and its
conclusions about `preToolUse` stand unchanged. This addendum answers a
different question — how a **turn-end** gate refuses on Copilot — and exists
because the two questions have different answers that were being read as one
contradiction.

Sources fetched **2026-09-01**:

- <https://docs.github.com/en/copilot/reference/hooks-reference>
- <https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/use-hooks>

## 1. The two stdout contracts are both correct, for different events

The finding above that "Copilot CLI uses stdout `permissionDecision` JSON for
denial, not Claude Code's exit-2 convention" is **scoped to `preToolUse` /
permission requests**, and remains accurate there.

`agentStop` is a different event with a different contract:

```
{ decision: "block" | "allow", reason: string }
```

with `"block"` forcing another agent turn using `reason` as the prompt. So
`decision`/`reason` and `permissionDecision`/`permissionDecisionReason` are not
a contradiction and neither source is stale — they describe different events.
`stride-stop-gate.sh` emits **exactly two keys**, `decision` and `reason`, and
deliberately does not hedge by also emitting the permission pair: a foreign key
invites a strict-parser rejection whose failure mode is silently *allowing* the
stop, and `permissionDecision` has no defined meaning on `agentStop`.

## 2. Exit 2 does not refuse on `agentStop` — the whole reason W2148 was scoped separately

<!-- canon:stop-hook-capability v1 -->

**Canon-governed — entry `stop-hook-capability` in `stride/docs/port-canon.md`.**
This section is this port's own statement of how its runtime ends a session and
how a stop is refused here: `agentStop` (PascalCase alias `Stop`), refused with
`{"decision":"block","reason":...}` on stdout at exit 0, with the runtime
capping at eight consecutive blocks. A change to the substance of that rule owes
a version bump in two places before the next release: that entry in the canon,
and this file's own anchor above.

On `agentStop`, a non-zero exit is **logged and skipped**; exit 2 is a warning.
Exit 2 denies only for `preToolUse` / permission requests. A gate ported
unchanged from Claude Code — where exit 2 *does* block — would therefore log its
refusal on every turn end and let the session finish anyway, with no error and
nothing to distinguish it from a gate that correctly found no work. No code path
in `stride-stop-gate.sh` or `.ps1` exits 2.

## 3. Runaway guard and `stop_hook_active`

Verbatim: *"After 8 consecutive `block` continuations, the CLI overrides the
hook and ends the turn anyway, to prevent an unbounded loop."* The `agentStop`
input payload carries `stop_hook_active` — true when the turn was already forced
to continue by a prior `block` from this hook — and the docs advise using it to
self-limit before hitting the cap.

The gate's own default budget is **2**, so it always yields three turn-ends
before the runtime override could fire. The cap is a backstop that is never
reached in normal operation; the gate's persisted counter is the guarantee, and
`stop_hook_active` is honoured as a cheap short-circuit rather than depended on.

## 4. Event names

`agentStop` (camelCase) with `Stop` as the documented PascalCase, VS Code
compatible alias. Both name the same event. `hooks.json` registers **`Stop`
only** — a loader honouring both spellings would double-fire the gate and
double-spend its block budget.

## 5. The registration shape — VERIFIED IN PART, and the gap is real

This is acceptance criterion 6 of W2148, and it is honestly only partly met.

**Verified (structural).** `hooks.json` is well-formed JSON; the `Stop` key
exists exactly once; its single entry carries no `matcher` (Stop is not
tool-scoped); its command resolves to `stride-stop-gate.sh`, which exists and is
executable; the `.ps1` is not separately registered; and the pre-existing
`PreToolUse` / `PostToolUse` entries still parse. Asserted by test 22n.

> **CORRECTION (2026-12-26, W3390).** `Stop` now has two entries. The first is
> still the gate, as described here; the second runs the waiting signal's
> `user-wait-end Stop`, with a 5-second timeout, prints nothing and never holds
> the turn. Test 22n asserts both.
>
> **CHANGED (2026-12-29, W3408).** The waiting signal's entry is now
> `user-wait-stop Stop` and comes first, so that it notes the gate's counter before
> the gate runs. The gate is the second entry. Test 22n asserts the order.

**Verified (documentary).** `Stop` is a documented event alias, and the
`decision`/`reason` contract, the exit-2 semantics, the 8-block cap and
`stop_hook_active` are all quoted above from the live reference.

**NOT verified (runtime).** That a live Copilot **parses this nested shape** for
`Stop`. The published hooks-file schema is a different, **flat** one:

```json
{"version":1,"hooks":{"agentStop":[{"type":"command","bash":"...","powershell":"...","timeoutSec":10}]}}
```

— no `matcher`, no inner `hooks` array, `bash`/`powershell` rather than
`command`, `timeoutSec` rather than `timeout`, and a required `"version": 1`.
But that schema governs `.github/hooks/NAME.json` and `~/.copilot/hooks/`,
whereas `hooks/hooks.json` is reached through **`plugin.json`'s `"hooks"`
pointer** — the plugin loader, whose schema GitHub does not publish. The two are
different files read by different loaders, which is why the flat schema does not
by itself refute the nested one.

**Two corroborations were considered and BOTH are weaker than they first look.
Neither is offered as evidence; they are recorded here so nobody re-derives
them and mistakes them for support.**

- *The Copilot CLI v1.0.36 release note* — "Fixed an issue where
  `preToolUse.matcher` was ignored" — quoted at line 41 of this document, in
  the pre-addendum skill-gate research. It presupposes that a matcher-bearing
  entry is parsed, but it names **`preToolUse` in camelCase**, which is the
  *published flat schema's* event spelling. It therefore says nothing about the
  nested **PascalCase** form used here.
- *This port's own `PreToolUse` / `PostToolUse` entries.* These corroborate
  only if they are themselves known to fire, and **nothing in this repository
  establishes that.** Treating them as evidence is circular.

So the honest position is that the nested form is **uncorroborated**, not
merely unverified at runtime. It is shipped because it is the shape the rest of
this plugin already uses and changing it would be an equally unverified guess,
not because evidence favours it.

**A registration that fails to parse is indistinguishable from a gate with
nothing to do.** If the gate never fires, the fix is one of: replace the `Stop`
entry with the flat form above, or rename the key to `agentStop`. Settling it
requires a live Copilot restart; the test suite invokes the gate script
directly and structurally cannot.

---

# Addendum (W2541): does a custom-agent call hold the turn, and does `agentStop` name running agents? — unmeasured

Two stride 1.81.0 changes are only worth having on a host that behaves a
particular way. W2254 asks the orchestrator to read the task's `key_files`
during the explorer's run, which is useful only if a `task-explorer`
invocation hands control back before the agent finishes. W2255 lets a stop go
through while a claim is held and a stride agent is still working, which needs
the turn-end hook's input to say which agents are working. stride took both
facts from logged Claude Code sessions, and the porting guide asks each port to
take its own. This addendum is stride-copilot's attempt.

## CLI version: unmeasured

**No Copilot CLI was available to observe.** The machine this was written on
has no `copilot` executable on `PATH` and no `~/.copilot` directory, so no
session ran, no logging hook was installed, and no log exists to keep or to
delete. Nothing below is a runtime observation. Both questions are open, and
this port acts as though the answer to each is the one that asks the least of
the host.

## What the published reference does say (fetched 2026-10-29)

Source: <https://docs.github.com/en/copilot/reference/hooks-reference>, the
same page the W2148 addendum quotes.

- **`agentStop` input.** The documented fields are `sessionId`, `timestamp`,
  `cwd`, `transcriptPath`, `stopReason` and `stop_hook_active` (snake_case
  equivalents in the VS Code compatible form). None of them is a list of
  agents or tasks, running or otherwise.
- **Agent lifecycle events exist.** `subagentStart` fires before a subagent
  runs and carries `agentName`; `subagentStop` fires "when a subagent completes
  normally, before returning results to the parent" and carries `agentId`,
  `agentType` and `agentName`. A custom agent's own scoped `Stop` hooks run at
  `SubagentStop`.
- **Background agents are mentioned, but only as notifications.** The
  `notification` event's types include one for "a background subagent finishes"
  and one for a background agent going idle. The page does not say whether a
  custom-agent invocation from a skill runs in the background, nor whether the
  calling turn waits for it.

**Verified (documentary):** the `agentStop` field list carries no agent list.
**NOT verified (runtime):** everything about timing — whether the parent turn
waits for `task-explorer`, and whether a live `agentStop` payload carries
fields the reference leaves out.

## Answers, as far as they go

1. **Does a `task-explorer` invocation hold the turn? Unmeasured.** The
   reference describes background subagents somewhere in Copilot, so a
   non-blocking call cannot be ruled out, but nothing shows that this port's
   invocation is one.
2. **Does the `agentStop` input list running agents? Unmeasured at runtime;
   documented as no.** No documented field would carry the list, and the gate
   reads only `stop_hook_active` and `cwd` from its input today.

## Decisions

- **W2254 — not applicable.** `skills/stride-subagent-workflow/SKILL.md`
  Phase 1 now says the call is waited on: the orchestrator's next action after
  invoking `task-explorer` is reading the summary it returns, and stride's
  advice to use that time for reading is not carried over. An instruction
  to work alongside an agent the host may not release the turn for would read
  as advice the session can follow when it may not be able to.
- **W2255 — not applicable.** `hooks/stride-stop-gate.sh` and
  `hooks/stride-stop-gate.ps1` are unchanged, and so is the `Stop` registration
  in `hooks/hooks.json`. stride's permit and its 30-minute
  `.stride/.stop-pending-since.json` bound key on the running-agent list; with
  no such list documented, porting them would mean building that list from
  `subagentStart` / `subagentStop` bookkeeping, which is a marker stride does
  not use and the porting guide says not to invent.

For the release entry, the items this port does not carry:

- W2254, reading `key_files` while `task-explorer` runs: unmeasured whether
  the invocation releases the turn, so Phase 1 waits on it instead.
- W2255, the held-claim stop permit while a stride agent runs: the documented
  `agentStop` input lists no agents, and no runtime payload was observed.
- W2255, the 30-minute bound on that permit: it limits a permit that is not
  there.

**Re-measure** when a Copilot CLI can be run: a throwaway project with no
credentials, project-local hooks on `preToolUse`, `postToolUse`,
`subagentStart`, `subagentStop` and `agentStop` that log the event name, a
clock and the top-level stdin keys, one `task-explorer` invocation with a slow
step in it, and the logs deleted afterwards. If the parent turn proceeds before
`subagentStop`, revisit W2254; if `agentStop` input turns out to carry a
running-agent field, revisit W2255 with whole-string agent-type matching.

---

# Addendum (W3005): how continuous mode waits on Copilot — unmeasured

stride 1.90.0 added continuous mode: when the Ready column is empty, or a
completed task is waiting for human review, the agent waits for more work
instead of stopping. The waiting is done by `hooks/stride-wait.sh` (and its
PowerShell twin), which polls the server without spending model turns. The
porting guide (`stride/docs/PORTING-continuous-mode.md`) asks each port to use
the host's own way of waiting: a background command that wakes the agent when
it exits, if the host has one; otherwise the script in the foreground, run
again after each `no task yet` or `no decision yet`. It also warns never to
make the wait window longer than the host's command time limit. This addendum
records which way this port uses, and why.

## CLI version: unmeasured

**No Copilot CLI was available to observe**, as for W2541: no `copilot` on
`PATH` and no `~/.copilot` directory on the machine this was written on. No
wait was timed against a real Copilot shell tool, and the manual test the task
names (explore the host's command time limit with the wait window) could not be
run. Nothing below is a runtime observation.

## What this repository and the published reference record

- **A Stop hook: yes.** `hooks/hooks.json` registers `Stop` to
  `hooks/stride-stop-gate.sh`, which refuses with a `{"decision":"block"}`
  document on stdout (§ 1–5 above). So the porting guide's waiting record and
  terminal state 5 apply here.
- **A background command that wakes the agent: not recorded.** The hooks
  reference mentions background *subagents*, and only as `notification` event
  types; nothing in this repository or that page describes a shell command
  that runs in the background and wakes the agent when it exits.
- **The shell tool's time limit: not recorded.** The only timeouts recorded
  here are hook budgets (the hook entries' timeouts in `hooks/hooks.json`), not
  the limit on a command the agent runs.

## Decisions

- **The wait runs in the foreground.** The agent runs `stride-wait.sh` and runs
  it again after each `no task yet` or `no decision yet`
  (`skills/stride-workflow/optional-continuous-mode.md` § The Wait Loop). Each
  window costs one model turn and nothing in between, which is what the
  porting guide allows when the host has no background wake-up.
- **The window default is 90 seconds, set in the scripts themselves**
  (`STRIDE_WAIT_WINDOW_S`; stride's default is 540). One window plus one
  request (`STRIDE_WAIT_MAX_TIME_S`, 15 seconds) is at most about 105 seconds,
  which stays under a two-minute command limit if Copilot has one. Setting it
  in the script, not in the skill, means the agent never has to type the
  variable for the default to hold. The interval, jitter and request-timeout
  defaults are stride's (60, 10 and 15 seconds), and every output line and exit
  code is stride's byte for byte.
- **The waiting record is written before every foreground run.** stride's
  other-environments path skips it because those hosts have no Stop gate; this
  one has, and a turn can still end between two windows or when the host kills
  a run.
- **Session ids.** The helper and the waiting record carry
  `CLAUDE_SESSION_ID` when it is identifier-shaped, else `unknown`; Copilot
  normally sets no such variable in the agent's shell, so `unknown` and the
  gate's 900-second window are the usual path. The gate reads the payload's
  `session_id`, else `CLAUDE_SESSION_ID`, as stride's does. It does not read
  the camelCase `sessionId` the agentStop input documents: the writers run in
  the agent's shell and never see the payload, so matching on it could only
  produce mismatches.
- **`stop` removes the loop-state file instead of writing a halt record.** This
  port's gate has no terminal-state records (stride's states 1–4). With no loop
  state and no held claim it permits a turn end, so removing that file is the
  equivalent of stride's halt record; a held claim is still caught from
  `.stride-env-cache`.
- **No command, no dispatcher, no activation marker.** Copilot has no
  slash-command system (`skills/stride-workflow/SKILL.md`), so the mode is
  turned on by the user's plain words or `STRIDE_CONTINUOUS=1` only. This port
  has no dispatcher mode or task runner, so stride's "continuous turns
  dispatcher mode on" rule and `review_rework` field are not carried, and no
  activation marker, so the wait scripts do not refresh one.

For the release entry, the items this port does not carry: the
`/stride:work-continuously` command, background wake-up, the halt record on
stop, dispatcher-mode rework, and the activation-marker refresh.

**Re-measure** when a Copilot CLI can be run, in a throwaway project with a
test board and no real credentials:

1. Run `STRIDE_WAIT_WINDOW_S=540 bash hooks/stride-wait.sh ready` against an
   empty Ready column from the agent's shell tool, time it, and note whether
   the call returns, is killed, or is detached. Then set the default to the
   longest window that returned, minus the 15-second request timeout.
2. Check whether the shell tool can start a command in the background and wake
   the agent when it exits. If it can, switch the wait loop to that and drop
   the per-window model turn.
3. Run the end-to-end check: start continuous mode with an empty Ready column,
   add a task, and confirm the agent claims it without user input; then
   complete a `needs_review` task, approve it on the board, and confirm the loop
   carries on.

# Addendum (W3390): when Copilot CLI waits for the user — read, not measured

stride W3378 reports `user_wait` while the agent waits for the user: a start
when a prompt opens and an end when the asking agent goes on. Claude Code gives
stride a hook for each. This addendum records which Copilot CLI hooks can stand
in for them, what this port does with them, and what it cannot see.

## CLI version: unmeasured

`copilot` was not installed on the machine this was written on, so there is no
version to report and nothing below was seen in a running session. Everything is
from two published sources, both read on 2026-12-26:

- [GitHub Copilot hooks reference](https://docs.github.com/en/copilot/reference/hooks-reference)
  ("the reference" below).
- [The Copilot CLI changelog](https://github.com/github/copilot-cli/blob/main/changelog.md)
  ("the changelog"), whose newest release was 1.0.129. Numbers in parentheses
  below are its releases.

## The three open questions

1. **Does a request that is approved by a rule also send a notification?** No,
   since 1.0.26: the changelog says the permission prompt notification runs only
   when a prompt is shown to the user, and 1.0.111 says the same of requests that
   Assisted Permissions approves. Before 1.0.26 a wait could be reported that
   nobody had to answer.
2. **Do the tool hooks run for `ask_user`?** Yes by the reference, which lists
   `ask_user` among the tool names a hook can match. A PascalCase `PreToolUse`
   hook is told the Claude name `AskUserQuestion` (1.0.62), a camelCase
   `preToolUse` hook `ask_user`, so the script and the matcher accept both.
3. **What runs after a no?** Neither source says. `postToolUse` runs only after
   a tool that succeeded (1.0.15). `postToolUseFailure` runs when a tool
   completes with a failure, and whether a refused call counts as one is not
   stated. What is certain is what comes next: the agent goes on, so its next
   tool call runs `PreToolUse`, or its turn ends and runs `Stop`. This port
   relies on those two and not on an event for the refusal. Esc at a permission
   prompt stops the turn instead (1.0.115), and no hook event is documented for
   a stopped turn.

## Decisions

### What starts a wait

| Hook | Condition | Kind |
|---|---|---|
| `Notification` | `notification_type` is `permission_prompt` | `permission` |
| `Notification` | `notification_type` is `elicitation_dialog` | `question` |
| `PreToolUse` | the tool is `ask_user` / `AskUserQuestion` | `question` |
| `Stop` | the main agent's turn ended by itself, 15 seconds ago (W3408, below) | `question` |

`permissionRequest` is not used. It runs before the rules decide, so it also
runs for requests nobody is asked about, and exit 2 there denies the request.
`Notification` is asynchronous and cannot hold the session up.

The other notification types (`agent_idle`, `agent_completed`,
`shell_completed`, `shell_detached_completed`) start nothing; since W3408 they say
that work in the background is over. The script
checks the type itself, in case a host ignores the matcher. A question that both
hooks report writes the same record, so it is one start.

### What ends a wait

| Hook | Whose wait it ends |
|---|---|
| `PreToolUse` of any tool but `ask_user` | the calling agent's, once it has been open for 1 to 2 seconds |
| `PostToolUse`, `PostToolUseFailure` of `ask_user` | the calling agent's, when it is a question |
| `Stop` | the main agent's |
| `SubagentStop` | that subagent's |
| `UserPromptSubmit` | every agent's |
| `SessionEnd` | every agent's |

- **The 1 to 2 seconds.** The scripts compare whole seconds and leave a record
  alone while the difference is below 2. Copilot runs the `PreToolUse` hooks of
  one message's tool calls together, so the hook of a call beside the one that
  needs permission may finish just after the prompt was reported. It must not
  end that prompt.
- **Another tool's result ends nothing.** A call that needed no permission can
  finish while the prompt of a call beside it is still open.
- **An agent is told from another by its agent id.** The reference says hooks
  that fire inside a subagent carry `agent_id` (or `agentId`), and the main
  agent's carry none.
- **`UserPromptSubmit` clears every agent** because the built-in general-purpose
  agent runs no `SubagentStop`: refused at its last call, it would otherwise
  leave its wait open.

**The event name is an argument** of each command in `hooks/hooks.json`, not a
field read from the input, because a camelCase input names no event. The
fields that are read are accepted as `notification_type`, `tool_name`,
`stop_reason` and `agent_id` and as `notificationType`, `toolName`, `stopReason`
and `agentId`.

### What stays undetected

- **The answer itself.** After a yes the wait lasts until the agent's next tool
  call or the end of its turn, so a command that runs for ten minutes shows as
  ten minutes of waiting.
- **A yes given at once.** When the agent's next tool call comes within the first
  1 to 2 seconds of the prompt, the start is still reported and the wait lasts
  until the event after it.
- **A turn stopped with Esc at the prompt.** No event is documented. The wait
  lasts until the user's next prompt, the end of the session, the completion or
  the next claim.
- **Whose prompt a notification is about.** The reference lists no agent id
  among the notification's own fields, and does not say whether the subagent
  fields are added. Without one, a subagent's prompt counts as the main agent's:
  the subagent's own next call does not end it, and a main agent that works on
  beside a background subagent ends it early.
- **Two prompts of one agent at once.** One record per agent is kept, so the
  agent's next tool call ends both.
- **A late notification.** One that arrives after the answer opens a wait that
  lasts until the agent's next event.
- **An `ask_user` call that nobody answers.** Autopilot answers it by itself
  (1.0.64). The wait is not reported when the result comes within a second, and
  otherwise lasts until it comes.
- **Anything in the cloud agent**, which has no `Notification` hook.

### The end of a turn (W3408)

A question written as plain text ends the turn, and only the user can start the
agent again, so `Stop` starts a wait too, with the kind `question`. The hook
does not read the agent's last message: the wait depends on the event alone.

- **The order of the two `Stop` hooks.** The reference says the hooks of one
  event run in order. `user-wait-stop` is therefore registered before the Stop
  gate: it notes the gate's counter line, the gate counts up when it refuses, and
  15 seconds later a background worker sends nothing when the line has changed.
- **Which stop.** Only one with `stop_reason` (or `stopReason`) `end_turn` and no
  agent id. One without the field starts nothing.
- **Work that still runs.** The reference documents no field in `Stop` for it,
  so the hooks keep markers, and a turn that ends with any of them is no wait:
  - a subagent, from `SubagentStart` or its first tool call to its
    `SubagentStop`. The built-in general-purpose agent runs neither of those two
    events, so once a tool call has shown it, it counts as working until the
    session or the claim ends;
  - a task tool's agent in the background, until `agent_completed` or
    `agent_idle`;
  - a shell command left in the background, until `shell_completed` or
    `shell_detached_completed`. The notifications name no command and no agent,
    so each takes away one marker of its kind;
  - a command with a line that ends in `&`, until the session or the claim ends.
- **What says that a tool call left something running is not documented.** The
  reference gives a tool's arguments no shape. The hooks look for `mode: "async"`
  or `detach: true` at the shell tool, `mode: "background"` or
  `run_in_background: true` at the task tool, and for a line of the shell tool's
  result such as `<command with shellId: 3 is still running after 30 seconds>`.
  The same words elsewhere in the output do not count, but a command that prints
  a line starting that way is taken as running. A task tool's result, which a subagent wrote, is not looked at. When Copilot uses other words, such work is not
  seen and the wait shows while it runs.
- **What ends it.** The user's next prompt, the main agent's next tool call and
  `SessionEnd`. So do `SubagentStop` and the four notifications above: the
  changelog says that Copilot resumes a session waiting on such work, so its next
  `Stop` starts the 15 seconds anew.
- **Not seen:** a general-purpose agent that has made no tool call yet and was
  not started in the background, a program left behind with `& disown`, work
  started before the current claim, and whether the last message asked anything. A shell command that the user stopped
  may report no end and then counts as running.

**Re-measure** when a Copilot CLI can be run, in a throwaway project with a test
board and no real credentials. Record `copilot --version`, then:

1. Register a hook on each event above that writes only its event name, the
   notification type, the tool name and whether an agent id is present, with a
   timestamp, to a local file. Never the whole input.
2. Ask for a command that needs permission and say yes, then no, then press Esc.
   Note which events follow each, and how long after the prompt.
3. Allow a command by a rule and confirm no `permission_prompt` arrives.
4. Start a shell command and an agent in the background and let the turn end.
   Write down only the option names and the first words of the two results, and
   which events follow the `Stop`. Then have the agent call `ask_user`, and note whether `elicitation_dialog` arrives
   as well and which tool name the hooks are told.
5. Have a subagent ask for permission, and note whether the notification names
   it.
6. Claim a test task, repeat step 2, and watch the agent's card on `/agents`.
