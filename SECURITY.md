# Security Model

This document describes what the **stride-copilot** plugin sends over the network for its claim heartbeat, session signal, step events and waiting signal, for a reviewer deciding whether to install it. Every claim is backed by the plugin's own code: [`hooks/stride-hook.sh`](hooks/stride-hook.sh), its PowerShell twin [`hooks/stride-hook.ps1`](hooks/stride-hook.ps1), and [`hooks/hooks.json`](hooks/hooks.json).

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
- **What reaches the model:** after a 409 with `claim_released`, `claim_expired` or `not_claim_holder`, the next `heartbeat-post` prints one fixed line, `this task is no longer yours - stop and run the next-task step`, as `additionalContext` and `systemMessage`. Nothing from the server's response is ever added to it, and it carries no decision, so it blocks nothing. A claim whose command output holds no usable reply prints another fixed line the same way (and to stderr when the `## before_doing` section failed), saying that the hook could not save a claim id and how to repair it. It quotes no output, token or URL. That output is untrusted: an object inside a cut-off reply or a task's own text is never taken for the reply, and only a positive whole number is written as the claim id.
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

While a task is claimed, the claim's and completion's Bash hooks, the `.stride.md` section runner and the `step` command the workflow skills run each post step events (W3332 and W3283, a port of stride W3273, W3274 and W3280).

- **Request:** `POST /api/tasks/<id>/activity` with the heartbeat's headers, hosts, token handling and limits (plain http only to a loopback API), and the body `{"claim_id":<n>,"events":[...],"client":{"plugin":"stride-copilot","version":"<v>"}}`. The events are `claim` `finished`; `complete` `started` with `skipped` events for the steps the completion's `workflow_steps` marks as not dispatched; `explorer`, `planner` and `reviewer` `started` and `finished`; and `after_doing` and `before_review` outcomes (`started`, `finished` or `failed`, with `attempt`, `duration_ms` and `reason_code` `timed_out`). No `agent_name` is sent.
- **Free text is two things only.** A skipped step's `reason`, read from `.stride/.outcomes-<IDENTIFIER>.json` (never through a symlink), and a failed hook's `failed_command`, each cut to 200 characters. **The failing command line can hold a secret**: it is sent as written in `.stride.md` and redacted by the server, which can only remove what it recognises. Keep secrets out of hook command lines.
- **The body never reaches a command line.** It goes to curl from a `0600` file under `.stride/` that is removed after the post; a command line reaches `jq` on stdin; the PowerShell twin's background posts rebuild fixed events in a child process from checked values.
- **Never sent:** the completion command, the tool input, hook output, task text other than those skip reasons, file contents or diffs. No subagent prompt is read: the port registers no subagent hook, and the `step` command takes two fixed words.
- **Local files:** `.stride/.step-sent.*` and `.stride/.hook-attempt.*` (empty markers) and `.stride/.agent-step.*` (a start time). Log lines in `.stride/heartbeat.log` carry `step=<name>` and fixed fields only.
- **What reaches the model:** only the fixed stop message after a 409. A step event never prints and never changes a hook's result.
- **Opt-out:** the heartbeat's opt-outs turn it off too.

## The waiting signal

While a task is claimed, the hooks tell the server when Copilot asks the user something and when the agent goes on (W3390, a port of stride W3378).

- **Request:** `POST /api/tasks/<id>/activity` with the heartbeat's headers, hosts, token handling and 2-second limit, and the body `{"claim_id":<n>,"events":[<event>],"client":{"plugin":"stride-copilot","version":"<v>"}}`. `<event>` is one of three fixed texts: `{"step":"user_wait","state":"started","kind":"permission"}`, the same with `"kind":"question"`, and `{"step":"user_wait","state":"finished"}`.
- **What is read:** the event's name is a fixed word in `hooks/hooks.json`. From the hook input the script takes three fields, inside `jq` (the PowerShell twin's JSON parser): the notification's type and the tool's name, each only compared with fixed names, and the agent id, checked against `A-Z a-z 0-9 _ -` and at most 64 characters. The input also holds the command, the notification's message and the prompt; nothing of those leaves the parser. With no wait open an end hook leaves before it reads the input; the PowerShell twin takes it in and drops it unparsed.
- **Never sent, logged or stored:** the prompt or question, the answer, the notification's message, the command, the tool's name and the session id. The agent id is only part of a local file name.
- **Local files:** `.stride/.user-wait.<task>.<claim>.<agent>` (the kind and the time it opened), `.stride/.user-wait-on.<task>.<claim>` (the kind the server was told), `.stride/.user-wait-lock.<task>.<claim>` (a process number and a random value) and `.stride/.user-wait-refused.<task>.<claim>`; the PowerShell twin's child also leaves empty `.stride/.user-wait-child.*` output files. Completing the task removes the first two, and the next claim removes all of an older claim's. Log lines in `.stride/heartbeat.log` carry `step=user_wait` and fixed fields only.
- **No decision:** the waiting commands print nothing and always exit 0, also on an error of their own, so they never approve, deny or change a request. `permissionRequest`, where an exit code can deny a request, is not registered.
- **Opt-out:** `STRIDE_LIVE_REPORTING` and `live_reporting: off` turn it off too.

## Other network calls

The claim's attachment download, the changed-files upload, the Stop gate and the continuous-mode wait script also call the same API URL; the README describes each. Not all of them keep the token off the command line yet: the changed-files upload and the `after_goal_status` check in `hooks/stride-hook.sh`, and the Stop gate in `hooks/stride-stop-gate.sh`, pass it as a curl `-H` argument, so it is visible in the process list while that bounded call runs.
