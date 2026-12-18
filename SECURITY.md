# Security Model

This document describes what the **stride-copilot** plugin sends over the network for its claim heartbeat and session signal, for a reviewer deciding whether to install it. Every claim is backed by the plugin's own code: [`hooks/stride-hook.sh`](hooks/stride-hook.sh), its PowerShell twin [`hooks/stride-hook.ps1`](hooks/stride-hook.ps1), and [`hooks/hooks.json`](hooks/hooks.json).

## Trust boundary

- **What runs on your machine:** the hook scripts above, and the shell commands **you** write in your project's `.stride.md`, which the hook runs around Stride API calls.
- **Where your secret lives:** `.stride_auth.md`, a project-local file you create and never commit. The hooks read its `API URL` and `API Token` lines and never log the token.
- **Where requests go:** only to the API URL in `.stride_auth.md`.

## The claim heartbeat

While a task is claimed, `hooks/stride-hook.sh heartbeat` (before every tool call) and `heartbeat-post` (after it) post at most once a minute, and the section runner posts between a long `.stride.md` section's commands on the same 60-second rule.

- **Request:** `POST /api/tasks/<id>/activity` with `Content-Type: application/json`, `User-Agent: curl/8.0 (stride-heartbeat)`, `Authorization: Bearer <token>` and the body `{"claim_id":<n>,"agent_name":"<agent>","events":[{"step":"heartbeat"}],"client":{"plugin":"stride-copilot","version":"<v>"}}`. `<id>` and `<n>` are digits; `agent_name` is left out unless it is at most 255 characters of `A-Z a-z 0-9 space . _ : ( ) / + -`; `client` is left out unless the version is at most 40 characters of `A-Z a-z 0-9 . + -`.
- **Never sent:** the tool input (the heartbeat never reads the hook's stdin, which carries it), hook output, task text, file contents or diffs.
- **Hosts:** the `.stride_auth.md` API URL only, and only when it is `https`, or plain `http` to exactly `localhost` or `127.0.0.1` with an optional port and path. Anything else sends nothing, because the token rides in every heartbeat. The bash post limits curl to `--proto '=http,https'`; the PowerShell post follows no redirect.
- **The token:** the bash twin hands it to curl on stdin (`-H @-`); the PowerShell twin starts a child process that re-reads `.stride_auth.md` itself. It never appears on a command line or in a log.
- **Limits:** a background post with a 2-second timeout; the hook always exits 0 and never blocks, slows or fails a tool call or a hook.
- **Local files:** `.stride-env-cache` gains `TASK_CLAIM_ID`, written from the claim's own response. Under `.stride/`: `.heartbeat-last` (a timestamp), `.heartbeat-stopped`, `.heartbeat-notice`, `.heartbeat-404`, and `heartbeat.log`, which holds fixed fields only: task id, HTTP status, the client's exit code and a server error code of `[a-z_]{1,40}`. Never the token, a header or a response body.
- **What reaches the model:** after a 409 with `claim_released`, `claim_expired` or `not_claim_holder`, the next `heartbeat-post` prints one fixed line, `this task is no longer yours - stop and run the next-task step`, as `additionalContext` and `systemMessage`. Nothing from the server's response is ever added to it, and it carries no decision, so it blocks nothing.
- **Opt-out:** `STRIDE_LIVE_REPORTING` set to `0`, `false`, `off` or `no`, or a `live_reporting: off` line in `.stride.md` outside a code fence, sends nothing.

## The session signal

While no task is claimed, the same `heartbeat` and `heartbeat-post` phases, and the section runner between a long section's commands, post a session signal at most once a minute (W3263, a port of stride W3261).

- **Request:** `POST /api/agent_sessions/signal` with the heartbeat's headers, hosts, token handling and limits, and the body `{"session_key":"<64 hex>","agent_name":"<agent>","activity":"<after_review|after_goal>","client":{"plugin":"stride-copilot","version":"<v>"}}`; `agent_name` and `activity` are left out when there is none.
- **Only the SHA-256 of the session id leaves the machine.** `session_key` is the lowercase hex SHA-256 of the hook input's `session_id` (or `CLAUDE_SESSION_ID`); the raw id is never sent and never written to disk. The `Bash` pre and post hooks read `session_id` and nothing else from their input (which also carries the tool input, so possibly a token); the heartbeat phases still never read stdin. Copilot's documented hook payload carries no `session_id`, so without one nothing is sent at all.
- **Never sent:** the raw session id, the tool input, hook output, task text, file contents or diffs.
- **Local files:** `.stride/.session-key` (the hash only, written only in a project with a `.stride.md`), `.stride/.heartbeat-completed` (the task id and claim id of the last successful completion), `.stride/.session-signal-last` (a timestamp) and `.stride/.session-signal-404`. Log lines start `signal` and carry fixed fields only; never the key, the token, a header or a response body.
- **What reaches the model:** nothing. A session signal never prints and never writes a stop notice.
- **Opt-out:** the heartbeat's opt-outs turn it off too.

## The step events

While a task is claimed, the claim's PostToolUse hook and the completion's PreToolUse hook (once `## after_doing` has passed) each post one step event (W3332, a port of stride W3273 and W3274).

- **Request:** `POST /api/tasks/<id>/activity` with the heartbeat's headers, hosts, token handling and limits, and the body `{"claim_id":<n>,"events":[...],"client":{"plugin":"stride-copilot","version":"<v>"}}`. The events are `claim` `finished`, or `complete` `started` followed by `skipped` events for the explorer, planner, implementation and reviewer steps the completion's `workflow_steps` marks as not dispatched. No `agent_name` is sent.
- **The only free text is each skipped step's `reason`,** read from `.stride/.outcomes-<IDENTIFIER>.json`, the file the completion's own payload is built from, cut to 200 characters. `reason_code` is sent only when it is one of six fixed values. A symlinked outcomes file or `.stride/` directory is never read.
- **The body never reaches a command line.** It goes to curl from a `0600` file under `.stride/` that is removed after the post; the PowerShell twin's claim post runs in a child process that rebuilds the fixed claim event from its task and claim ids, so no free text is passed as an argument.
- **Never sent:** the completion command, the tool input, hook output, task text other than those reasons, file contents or diffs. Copilot has no subagent dispatch hook, so no subagent prompt is ever read.
- **Local files:** `.stride/.step-sent.<task>.<claim>.<step>` (empty markers, one per step sent). Log lines in `.stride/heartbeat.log` carry `step=claim` or `step=complete` and fixed fields only.
- **What reaches the model:** nothing. A step event never prints and never blocks the tool call.
- **Opt-out:** the heartbeat's opt-outs turn it off too.

## Other network calls

The claim's attachment download, the changed-files upload, the Stop gate and the continuous-mode wait script also call the same API URL; the README describes each. Not all of them keep the token off the command line yet: the changed-files upload and the `after_goal_status` check in `hooks/stride-hook.sh`, and the Stop gate in `hooks/stride-stop-gate.sh`, pass it as a curl `-H` argument, so it is visible in the process list while that bounded call runs.
