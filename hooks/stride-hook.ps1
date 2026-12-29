# stride-hook.ps1 — Bridges GitHub Copilot's PreToolUse/PostToolUse hooks to Stride .stride.md hook execution
#
# PowerShell companion to stride-hook.sh for Windows compatibility.
# Called by GitHub Copilot's PreToolUse/PostToolUse hooks (configured in hooks.json).
# Receives hook JSON on stdin, determines if the Bash command is a Stride API call,
# and if so, parses and executes the corresponding .stride.md section.
#
# Usage: echo '{"tool_input":{"command":"curl ..."}}' | pwsh stride-hook.ps1 <pre|post>
#
# Exit codes:
#   0 — Success (or not a Stride API call)
#   2 — Hook command failed (blocks the tool call in PreToolUse context)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# --- Arguments and paths ---
$Phase = if ($args.Count -gt 0) { $args[0] } else { '' }
$ProjectDir = if ($env:CLAUDE_PROJECT_DIR) { $env:CLAUDE_PROJECT_DIR } else { '.' }
$StrideMd = Join-Path $ProjectDir '.stride.md'
$EnvCache = Join-Path $ProjectDir '.stride-env-cache'

# (D602) A project folder can hold files someone else made, so no write to the
# plugin's state may follow a link out of it.

# The attributes of what is at $Path itself, a link (a dangling one too) never
# followed; -1 when nothing is there.
function Get-StridePathAttribute {
    param([string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    return [int](New-Object System.IO.FileInfo($full)).Attributes
}

function Test-StrideLink {
    param([string]$Path)
    $a = Get-StridePathAttribute -Path $Path
    return ($a -ne -1 -and ($a -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# Removes a link and leaves what it points at alone. Anything else stays.
function Remove-StrideLink {
    param([string]$Path)
    if (-not (Test-StrideLink -Path $Path)) { return }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    try { [System.IO.File]::Delete($full) } catch { }
    # Windows removes a link to a directory only as a directory.
    if (Test-StrideLink -Path $Path) { try { [System.IO.Directory]::Delete($full, $false) } catch { } }
}

# Renames the finished temporary file $Tmp onto the state file $Dest. A link
# there is removed first: Move-Item would move INTO a linked directory. Throws
# when it cannot, so the caller's catch cleans up.
function Move-StrideStateFile {
    param([string]$Tmp, [string]$Dest)
    Remove-StrideLink -Path $Dest
    if ((Test-StrideLink -Path $Dest) -or (Test-Path -LiteralPath $Dest -PathType Container)) {
        throw 'the state path is not a file'
    }
    Move-Item -LiteralPath $Tmp -Destination $Dest -Force -ErrorAction Stop
}

# True while .stride may be used: a real directory, or absent. A link, or
# anything else of that name, is never used, and nothing is then recorded.
function Test-StrideDirOk {
    $a = Get-StridePathAttribute -Path (Join-Path $ProjectDir '.stride')
    if ($a -eq -1) { return $true }
    return (($a -band [int][System.IO.FileAttributes]::ReparsePoint) -eq 0 -and
        ($a -band [int][System.IO.FileAttributes]::Directory) -ne 0)
}

# The state directory. While .stride is not used this names a place below a
# file, where no path can exist: every read finds nothing, every write fails.
function Get-StrideDir {
    if (Test-StrideDirOk) { return (Join-Path $ProjectDir '.stride') }
    if ($env:OS -eq 'Windows_NT') { return (Join-Path $PSCommandPath '.stride') }
    return '/dev/null/.stride'
}

# Writes $Text to the state file $Dest through a temporary file and a rename, as
# UTF-8 with no byte-order mark. -Append adds to it only while it is a regular
# file; anything else is replaced, never written through. $false when it cannot.
function Write-StrideStateFile {
    param([string]$Dest, [string]$Text, [switch]$Append)
    $tmp = $null
    try {
        $dir = Get-StrideDir
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        }
        # Absolute: .NET resolves a relative path against another directory.
        $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
        if ($Append -and (Test-Path -LiteralPath $full -PathType Leaf) -and -not (Test-StrideLink -Path $full)) {
            [System.IO.File]::AppendAllText($full, $Text)
            return $true
        }
        $tmp = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
            (Join-Path $dir ('state.' + [guid]::NewGuid().ToString('N'))))
        [System.IO.File]::WriteAllText($tmp, $Text)
        Move-StrideStateFile -Tmp $tmp -Dest $full
        return $true
    } catch {
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        return $false
    }
}

# Creates the empty state file $Path, only where nothing exists: $false when
# something does. The link test is for Windows, where CreateNew follows a link to
# nothing and makes the file it points at.
function New-StrideStateFile {
    param([string]$Path)
    if (Test-StrideLink -Path $Path) { return $false }
    try {
        [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write).Dispose()
        return $true
    } catch { return $false }
}

# The bash twin's stride_agent_links_clear: before every Bash command, removes the
# links in .stride, whatever their names, and those one folder down, since the
# skills' own commands write there with a plain > or tee. Real files stay.
# attachments is left alone: a download through a link there is refused below.
function Clear-StrideAgentLinks {
    param([string]$Dir, [int]$Depth = 2)
    foreach ($n in @([IO.Directory]::GetFileSystemEntries($Dir))) {
        if ($Depth -eq 2 -and [IO.Path]::GetFileName($n) -ceq 'attachments') { continue }
        if (Test-StrideLink -Path $n) { Remove-StrideLink -Path $n }
        elseif ($Depth -gt 1 -and [IO.Directory]::Exists($n)) { Clear-StrideAgentLinks -Dir $n -Depth ($Depth - 1) }
    }
}
if ($Phase -ceq 'pre' -and (Test-StrideDirOk) -and
    (Test-Path -LiteralPath (Join-Path $ProjectDir '.stride') -PathType Container)) {
    try { Clear-StrideAgentLinks -Dir (Get-StrideDir) } catch { }
}
# A cache that is a link would be read through it, and the text of the file it
# points at, such as the credentials, copied into the project.
if (($Phase -ceq 'pre' -or $Phase -ceq 'post') -and (Test-StrideLink -Path $EnvCache)) { Remove-StrideLink -Path $EnvCache }

# (D118) Canonical API-response snapshot. When present, after_goal detection,
# env forwarding, and the claim env-cache refresh prefer it over the harness-
# truncatable tool_response.stdout. Best-effort fast path only — the reliability
# guarantee is D119's hook-initiated fresh call.
$ResponseFile = Join-Path (Get-StrideDir) '.last-api-response.json'

# (W2147) Loop state — the mirror of the bash twin's $LOOP_STATE_FILE. The Stop
# gate cannot refuse an action it has no evidence for, so a successful
# completion records that it happened and the next claim clears it. Written by
# the hook rather than the agent on purpose: an agent-written marker is exactly
# as skippable as the instruction it replaces.
$LoopStateFile = Join-Path (Get-StrideDir) '.loop-state.json'

# (W2526) The RAW text of the proven claim's `data` object, kept for the
# attachment download that runs after the before_doing section. Declared here
# because Set-StrictMode makes reading an unset variable an error.
$script:AttachmentTaskText = $null
# (D602) The claim's cache lines while .stride is not used and none is written.
$script:ClaimCacheLines = $null
# (W3251, port of stride W3188) The claim's claim_id, kept as TASK_CLAIM_ID
# for the heartbeat. Set only inside the claim arm's proven-identity branch.
# Declared here because Set-StrictMode makes reading an unset variable an error.
$script:TaskClaimId = ''
# (W3332) The task id a claim proved, for the claim finished step event; set
# only beside TaskClaimId, in the proven branch.
$script:TaskOwnerId = ''
# (W2526) When this hook started, so the attachment deadline stays inside the
# host's 300 s hook timeout however long the before_doing section ran.
$script:HookStartUtc = [DateTime]::UtcNow

# --- (D494, a port of stride D280) .stride-env-cache value quoting ---
#
# The bash twin reads this cache too, so every value is written the way the
# bash twin's sq_escape writes it, and this twin's loader unquotes it exactly.
# The writer change and the loader change have to land together: escaped
# writers with a verbatim loader would hand every consumer a quoted value, and
# a verbatim writer lets a server-supplied title add a record of its own.

# Quote a value the way bash's sq_escape does: wrap in
# single quotes and render every embedded ' as the four characters '\'' (close,
# escaped literal quote, reopen). Inside single quotes bash treats $, backtick
# and backslash as inert, so a hostile value stays data.
#
# .Replace(), NOT -replace: -replace is regex and its replacement string treats
# $ specially, which a later edit could trip over.
function ConvertTo-ShSingleQuoted {
    param([string]$Value)
    if ($null -eq $Value) { $Value = '' }
    return "'" + $Value.Replace("'", "'\''") + "'"
}

# Flatten every line terminator a reader of this cache might honour, before
# quoting, so a server-supplied value can never start a second cache line in
# this twin's line-based loader.
function ConvertTo-FlatEnvValue {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return ($Value -replace '[\r\n\u0085\u2028\u2029]', ' ')
}

# The exact inverse of ConvertTo-ShSingleQuoted, for the bulk loader, which
# must unquote or every consumer sees a value wrapped in quotes.
#
# NOT a .Trim("'"): trimming is not the inverse of the escaper. On 'a'\''b' it
# would leave the interior \'' in place, and on a value that legitimately ends
# in a quote it eats real data.
#
# A value without surrounding quotes is returned verbatim; the loader refuses
# such a value before it gets here (D602).
function ConvertFrom-ShSingleQuoted {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value.Length -lt 2) { return $Value }
    if ($Value[0] -ne "'" -or $Value[$Value.Length - 1] -ne "'") { return $Value }
    return $Value.Substring(1, $Value.Length - 2).Replace("'\''", "'")
}

# The after_goal env keys come from the server. (D602) Only the names the cache
# may hold are taken: any other, such as BASH_ENV or PATH, would change how the
# section's commands run.
function Test-EnvCacheKey {
    param([string]$Key)
    return ($script:StrideCacheKeys -ccontains $Key)
}

# (D602) The names .stride-env-cache may hold, as in the bash twin's
# STRIDE_CACHE_KEYS. Any other name in it is ignored.
$script:StrideCacheKeys = @(
    'TASK_ID', 'TASK_IDENTIFIER', 'TASK_TITLE', 'TASK_DESCRIPTION', 'TASK_STATUS',
    'TASK_COMPLEXITY', 'TASK_PRIORITY', 'TASK_NEEDS_REVIEW', 'TASK_CLAIM_ID',
    'TASK_BASE_REF', 'TASK_BASE_REF_TRUSTED', 'TASK_DIRTY_BASELINE',
    'BOARD_ID', 'BOARD_NAME', 'COLUMN_ID', 'COLUMN_NAME', 'AGENT_NAME',
    'GOAL_ID', 'GOAL_IDENTIFIER', 'GOAL_TITLE', 'GOAL_DESCRIPTION'
)

# Parse .stride-env-cache lines into Key/Value records for the bulk loader, as
# the bash twin's filter_cache_records does. A record is a known name and one
# complete quoted value, which can span lines; any other is left out, and a
# "KEY=value" line inside a quoted title is never a record of its own. Lines that
# end inside a quote give no records at all.
function Get-EnvCacheRecords {
    param([string[]]$Lines)
    $records = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Lines) { return @() }
    $inq = $false
    $esc = $false
    $rec = ''
    foreach ($raw in $Lines) {
        $line = ([string]$raw).TrimEnd([char]13)
        if ($inq) { $rec = $rec + "`n" + $line } else { $rec = $line }
        foreach ($ch in $line.ToCharArray()) {
            if ($inq) { if ($ch -eq [char]39) { $inq = $false } }
            elseif ($esc) { $esc = $false }
            elseif ($ch -eq [char]92) { $esc = $true }
            elseif ($ch -eq [char]39) { $inq = $true }
        }
        if ($inq) { continue }
        $eq = $rec.IndexOf('=')
        if ($eq -lt 1) { continue }
        $key = $rec.Substring(0, $eq)
        $value = $rec.Substring($eq + 1)
        if ($script:StrideCacheKeys -cnotcontains $key) { continue }
        if ($value -cnotmatch "\A'[^']*(?:'\\''[^']*)*'\z") { continue }
        # git takes a base that starts with a dash as an option.
        if ($key -ceq 'TASK_BASE_REF' -and $value.StartsWith("'-")) { continue }
        $records.Add([pscustomobject]@{ Key = $key; Value = (ConvertFrom-ShSingleQuoted -Value $value) })
    }
    if ($inq) {
        [Console]::Error.WriteLine('stride-hook: env cache could not be read (unterminated quote); continuing without cached values')
        return @()
    }
    return $records.ToArray()
}

# --- (W3251) Heartbeat-only path, a port of stride W3188 and W3189 ----------
# Mirror of the block of the same name in stride-hook.sh, which carries the
# full rationale. hooks.json runs `stride-hook.sh heartbeat` before every tool
# call and `stride-hook.sh heartbeat-post` after it (W3189); on native Windows
# that execs this script with the same phase.
#
# THIS PATH NEVER READS STDIN: it is dispatched here, above the StreamReader
# that reads the hook input, and nothing below opens standard input. The tool
# input can hold a token.
#
# The post runs in a child process (`heartbeat-send <task id> <claim id>`) so
# the tool call never waits for it. The child re-reads the token from
# .stride_auth.md itself, so no secret ever rides in a command line. Its request
# matches the bash twin's byte for byte: method, path, Content-Type, User-Agent,
# Authorization and body.
#
# (W3263, a port of stride W3261) With no claim held -- no cached task:claim
# pair, one a 409 stopped, or one a successful completion recorded in
# .stride/.heartbeat-completed -- the same path sends the session signal
# instead: POST /api/agent_sessions/signal from a `session-signal-send <key>
# <activity>` child, keyed by the SHA-256 of the session id. Copilot's
# documented hook payload carries no session_id, so without one (or
# CLAUDE_SESSION_ID) no key exists and nothing is sent.

# (W3332, a port of stride W3273) The workflow_steps reason_code values a
# skipped step event may carry: the server's WorkflowSteps.skip_reason_codes/0.
$script:StrideStepReasonCodes = @('decision_matrix_skip', 'ran_inline', 'hook_body_empty',
                                  'subsumed_by_task_spec', 'folded_into_prior_step', 'matrix_deviation')
$script:StrideHeartbeatInterval = 60
# (W3280) Hook outcome state for this hook run: the bash twin's
# STRIDE_ACTIVITY_DOWN, STRIDE_REVIEW_HELD_TID and STRIDE_OUTCOME_*.
$script:StrideActivityDown = $false
# The time this hook run's foreground activity posts took together, which
# share one 2-second budget (Invoke-StrideStepPost), and the last post's time.
$script:StrideActivitySpentMs = 0
$script:StrideLastPostMs = 0
# (W3378) The HTTP status of the last activity post, 000 when it got no answer;
# only the waiting signal's worker reads it.
$script:StrideLastPostCode = ''
$script:StrideReviewHeldTid = ''
$script:StrideOutcome = $null
# (W3283) The task a completion command names, set from Get-CopilotCompleteRoute
# before the section runs; stride fills the same from its route parser.
$StrideRoute = $null
$script:StrideHeartbeatUa = 'curl/8.0 (stride-heartbeat)'
# (W3189) The fixed stop text, ASCII on purpose (no BOM here, so Windows
# PowerShell 5.1 would misread an em dash); byte-identical to the bash twin.
$script:StrideStopNotice = 'this task is no longer yours - stop and run the next-task step'

# True when STRIDE_LIVE_REPORTING is 0, false, off or no, in any case.
function Test-StrideLiveReportingEnvOff {
    $v = [string]$env:STRIDE_LIVE_REPORTING
    return ($v -in @('0', 'false', 'off', 'no'))
}

# True when .stride.md holds a `live_reporting: off` line (or false, no, 0)
# outside a ``` fence.
function Test-StrideLiveReportingFileOff {
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return $false }
    $fence = $false
    foreach ($l in [IO.File]::ReadAllLines($StrideMd)) {
        if ($l -match '^[ \t]*```') { $fence = -not $fence; continue }
        if ((-not $fence) -and ($l -imatch '^live_reporting:[ \t]*(off|false|no|0)[ \t]*\z')) { return $true }
    }
    return $false
}

# TASK_ID, TASK_CLAIM_ID and AGENT_NAME from the env cache, read the same
# quote-aware way the bash twin reads them: a record starts only outside
# quotes, so a forged line inside a multi-line description is skipped, and only
# single-line values with no embedded quote are taken. The last record wins.
function Read-HeartbeatCache {
    $r = @{ TaskId = ''; ClaimId = ''; Agent = '' }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return $r }
    $text = [IO.File]::ReadAllText($EnvCache, [Text.Encoding]::GetEncoding(28591))
    $inq = $false
    $esc = $false
    foreach ($line in ($text -split "`n")) {
        if (-not $inq) {
            foreach ($k in @('TASK_ID', 'TASK_CLAIM_ID', 'AGENT_NAME')) {
                if (-not $line.StartsWith("$k=", [StringComparison]::Ordinal)) { continue }
                $v = $line.Substring($k.Length + 1)
                if ($v.EndsWith("`r")) { $v = $v.Substring(0, $v.Length - 1) }
                $val = ''
                if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) {
                    $inner = $v.Substring(1, $v.Length - 2)
                    if ($inner.IndexOf("'") -lt 0) { $val = $inner }
                }
                switch ($k) {
                    'TASK_ID' { $r.TaskId = $val }
                    'TASK_CLAIM_ID' { $r.ClaimId = $val }
                    'AGENT_NAME' { $r.Agent = $val }
                }
            }
        }
        foreach ($ch in $line.ToCharArray()) {
            if ($inq) { if ($ch -eq [char]39) { $inq = $false } }
            elseif ($esc) { $esc = $false }
            elseif ($ch -eq [char]92) { $esc = $true }
            elseif ($ch -eq [char]39) { $inq = $true }
        }
    }
    return $r
}

# True when a heartbeat is due: the stamp is missing, unreadable, not a number,
# more than 60 seconds old, or in the future.
function Test-HeartbeatDue {
    param([string]$Stamp, [long]$Now)
    if (-not (Test-Path -LiteralPath $Stamp -PathType Leaf)) { return $true }
    $last = ''
    try { $last = ([IO.File]::ReadAllText($Stamp) -split "`n")[0] } catch { return $true }
    if ($last.EndsWith("`r")) { $last = $last.Substring(0, $last.Length - 1) }
    if ($last -notmatch '^[0-9]{1,12}\z') { return $true }
    $age = $Now - [long]$last
    return (($age -gt $script:StrideHeartbeatInterval) -or ($age -lt 0))
}

# The plugin version from plugin.json at the plugin root (one level above hooks/), or ''.
function Get-StridePluginVersion {
    try {
        $manifest = Join-Path (Join-Path (Split-Path -Parent $PSCommandPath) '..') 'plugin.json'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { return '' }
        foreach ($l in [IO.File]::ReadAllLines($manifest)) {
            if ($l -match '^\s*"version"\s*:\s*"([^"]*)"') {
                $v = $Matches[1]
                if ($v -cmatch '^[0-9A-Za-z.+-]{1,40}\z') { return $v }
                return ''
            }
        }
    } catch { }
    return ''
}

# The request body, built by hand in the bash twin's fixed key order.
# (W3273) -Events, optional, is the events list without its brackets, for a
# step event; the heartbeat passes none and its bytes are unchanged.
function New-HeartbeatBody {
    param([string]$ClaimId, [string]$Agent, [string]$Version, [string]$Events = '')
    if (-not $Events) { $Events = '{"step":"heartbeat"}' }
    $b = '{"claim_id":' + $ClaimId
    if ($Agent -cmatch '^[A-Za-z0-9 ._:()/+-]{1,255}\z') { $b += ',"agent_name":"' + $Agent + '"' }
    $b += ',"events":[' + $Events + ']'
    if ($Version) { $b += ',"client":{"plugin":"stride-copilot","version":"' + $Version + '"}' }
    return ($b + '}')
}

# The production API URL and token from .stride_auth.md and nothing else: no
# fallback to the tool input, whose text a project can shape. Every request this
# script makes takes them from here (D602), and a caller that gets an empty Url
# or Token sends nothing. Validated so a CR or LF never reaches a header.
function Read-HeartbeatAuth {
    $r = @{ Url = ''; Token = '' }
    $auth = Join-Path $ProjectDir '.stride_auth.md'
    if (-not (Test-Path -LiteralPath $auth -PathType Leaf)) { return $r }
    $url = ''
    $tok = ''
    foreach ($l in [IO.File]::ReadAllLines($auth)) {
        if (-not $url -and $l -match '\*\*API URL:\*\*' -and $l -match '`https?://[^`]*|https?://[^`<>)"\s]+') { $url = $Matches[0].TrimStart('`') }
        if (-not $tok -and $l -match '\*\*API Token:\*\*' -and $l -match '`([^`]+)`') { $tok = $Matches[1] }
    }
    if ($url.EndsWith('/')) { $url = $url.Substring(0, $url.Length - 1) }
    # Plain http only to a loopback API: the token rides in every heartbeat, so
    # it never crosses a network in clear. The host is anchored exactly, as the
    # attachment fetch anchors it, with an optional port and path; a prefix
    # match would admit a DNS name such as 127.0.0.1.example.com.
    if (($url -cmatch '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?\z') -and
        (($url -cmatch '^https://') -or ($url -cmatch '^http://(localhost|127\.0\.0\.1)(:[0-9]+)?(/[A-Za-z0-9._/-]*)?\z'))) { $r.Url = $url }
    if ($tok -cmatch '^[A-Za-z0-9._~+/=-]+\z') { $r.Token = $tok }
    if ($r.Url -like 'http://*' -and $PSVersionTable.PSVersion.Major -ge 6) {
        # (D602) PowerShell 7 sends even a request to this computer through a
        # proxy named in http_proxy; Windows PowerShell never does.
        [System.Net.Http.HttpClient]::DefaultProxy = New-Object System.Net.WebProxy
    }
    return $r
}

# One line to .stride/heartbeat.log, rotated once past 64 KiB. Fixed fields
# only: never the token, a header or a response body.
function Write-HeartbeatLog {
    param([string]$Line)
    try {
        $dir = Get-StrideDir
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $log = Join-Path $dir 'heartbeat.log'
        if ((Test-Path -LiteralPath $log -PathType Leaf) -and ((Get-Item -LiteralPath $log).Length -gt 65536)) {
            Move-StrideStateFile -Tmp $log -Dest "$log.1"
        }
        $ts = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $null = Write-StrideStateFile -Dest $log -Text "$ts $Line`n" -Append
    } catch { }
}

# (W3189) True for the 409 codes that mean this agent no longer holds the
# claim. Any other 409 still stops the heartbeat, with no notice.
function Test-HeartbeatStopCode {
    param([string]$Code)
    return ($Code -cin @('claim_released', 'claim_expired', 'not_claim_holder'))
}

# (W3189) Leaves .stride/.heartbeat-notice holding "tid:cid code", written to a
# temp file and moved so a reader never sees half a line.
function Write-HeartbeatNotice {
    param([string]$TaskId, [string]$ClaimId, [string]$Code)
    $dir = Get-StrideDir
    $null = Write-StrideStateFile -Dest (Join-Path $dir '.heartbeat-notice') -Text "${TaskId}:${ClaimId} $Code`n"
}

# (W3189) The one line the PostToolUse heartbeat prints for a stop notice: exit
# 0 with additionalContext for the model and systemMessage for the user. No
# decision or continue key, so the tool call is never blocked.
function Get-HeartbeatStopJson {
    return ('{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"' + $script:StrideStopNotice +
        '"},"systemMessage":"' + $script:StrideStopNotice + '"}')
}

# (W3189) Hands a pending stop notice to the agent exactly once. Claimed by a
# rename, so of two racing heartbeats only one prints; printed only while the
# env cache still names the same task:claim pair, else dropped. Runs before the
# due check and whatever STRIDE_LIVE_REPORTING says.
function Invoke-HeartbeatNoticeDelivery {
    $dir = Get-StrideDir
    $notice = Join-Path $dir '.heartbeat-notice'
    if (-not (Test-Path -LiteralPath $notice -PathType Leaf)) { return }
    $taken = Join-Path $dir ('.heartbeat-notice-taken.' + $PID)
    try { [IO.File]::Move($notice, $taken) } catch { return }
    $line = ''
    try { $line = ([IO.File]::ReadAllText($taken) -split "`n")[0] } catch { }
    Remove-Item -Force -LiteralPath $taken -ErrorAction SilentlyContinue
    if ($line.EndsWith("`r")) { $line = $line.Substring(0, $line.Length - 1) }
    $pair = ($line -split ' ', 2)[0]
    $c = Read-HeartbeatCache
    if (-not $c.TaskId -or -not $c.ClaimId) { return }
    if ($pair -cne ($c.TaskId + ':' + $c.ClaimId)) { return }
    [Console]::Out.Write((Get-HeartbeatStopJson) + "`n")
    [Console]::Out.Flush()
}

# The post, run in the `heartbeat-send` child. Always returns; never throws.
function Send-StrideHeartbeat {
    param([string]$TaskId, [string]$ClaimId)
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $cache = Read-HeartbeatCache
    $body = New-HeartbeatBody -ClaimId $ClaimId -Agent $cache.Agent -Version (Get-StridePluginVersion)
    Invoke-StrideActivityPost -TaskId $TaskId -ClaimId $ClaimId -Body $body -Url $auth.Url -Token $auth.Token
}

# (W3273) One activity request and its answer, shared by the heartbeat and the
# step events: the bash twin's stride_heartbeat_send. -Label, optional, is the
# step a step event reports (claim or complete): its log lines name it, and an
# accepted step post also refreshes the heartbeat stamp. Never throws.
# (W3280) -NoNotice: a 409 stops the pair as usual but leaves no stop notice,
# for a before_review post after a completion. A post that got no answer sets
# $script:StrideActivityDown, so the rest of this hook run posts no more steps.
# -TimeoutSec is the request's limit (2 unless Invoke-StrideStepPost lowers it),
# and $script:StrideLastPostMs the time the request took.
function Invoke-StrideActivityPost {
    param([string]$TaskId, [string]$ClaimId, [string]$Body, [string]$Url, [string]$Token, [string]$Label = '',
        [switch]$NoNotice, [int]$TimeoutSec = 2)
    $dir = Get-StrideDir
    $who = if ($Label) { "task=$TaskId step=$Label" } else { "task=$TaskId" }
    $code = '000'
    $text = ''
    $transport = ''
    if ($TimeoutSec -lt 1 -or $TimeoutSec -gt 2) { $TimeoutSec = 2 }
    $script:StrideLastPostMs = 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = Invoke-WebRequest -Uri ($Url + '/api/tasks/' + $TaskId + '/activity') -Method Post `
            -Headers @{ Authorization = 'Bearer ' + $Token } -ContentType 'application/json' `
            -Body ([Text.Encoding]::UTF8.GetBytes($body)) -UserAgent $script:StrideHeartbeatUa `
            -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 0 -ErrorAction Stop
        $code = ([int]$resp.StatusCode).ToString()
        $content = $resp.Content
        if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
        $text = [string]$content
    } catch {
        $ex = $_.Exception
        $hasResponse = $false
        try {
            if ($ex.PSObject.Properties.Match('Response').Count -gt 0 -and $null -ne $ex.Response) {
                $code = ([int]$ex.Response.StatusCode).ToString()
                $hasResponse = $true
            }
        } catch { }
        if ($hasResponse) {
            try {
                if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                    $text = [string]$_.ErrorDetails.Message
                } elseif ($ex.Response -is [System.Net.WebResponse]) {
                    $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
                    $text = $reader.ReadToEnd()
                }
            } catch { }
        } else {
            $msg = [string]$ex.Message
            $transport = if ($msg -match '(?i)time(d)?[ -]?out|canceled|cancelled') { 'timeout' } else { 'transport' }
        }
    }
    $sw.Stop()
    $script:StrideLastPostMs = [long]$sw.ElapsedMilliseconds
    $script:StrideLastPostCode = $code
    if ($code -eq '000') { $script:StrideActivityDown = $true }
    $err = ''
    if ($text -match '"error"\s*:\s*"([a-z_]{1,40})"') { $err = $Matches[1] }
    if ($code -match '^2[0-9][0-9]\z') {
        Remove-Item -Force -LiteralPath (Join-Path $dir '.heartbeat-404') -ErrorAction SilentlyContinue
        if ($text -notmatch '"directive"\s*:\s*null') { Write-HeartbeatLog "$who http=$code directive_ignored" }
        if ($Label) {
            $null = Write-HeartbeatStamp -Stamp (Join-Path $dir '.heartbeat-last') -Value ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        }
    } elseif ($code -eq '404') {
        $marker = Join-Path $dir '.heartbeat-404'
        # Test-Path calls a link to nothing an existing file.
        if (-not (Test-Path -LiteralPath $marker) -or (Test-StrideLink -Path $marker)) {
            $null = Write-StrideStateFile -Dest $marker -Text ''
            $e404 = if ($err) { $err } else { 'not_found' }
            Write-HeartbeatLog "$who http=404 error=$e404 (logged once)"
        }
    } elseif ($code -eq '409') {
        # (W3189) The three claim-gone codes also leave a stop notice.
        if ((-not $NoNotice) -and (Test-HeartbeatStopCode -Code $err)) { Write-HeartbeatNotice -TaskId $TaskId -ClaimId $ClaimId -Code $err }
        $null = Write-StrideStateFile -Dest (Join-Path $dir '.heartbeat-stopped') -Text "${TaskId}:${ClaimId}`n"
        $e409 = if ($err) { $err } else { 'conflict' }
        Write-HeartbeatLog "$who http=409 error=$e409 stopped"
    } elseif ($transport) {
        Write-HeartbeatLog "$who http=000 error=$transport"
    } else {
        $suffix = if ($err) { " error=$err" } else { '' }
        Write-HeartbeatLog "$who http=$code$suffix"
    }
}

# (W3261) SHA-256 of a string (UTF-8) as 64 lowercase hex characters.
function Get-StrideSha256Hex {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text))
    } finally { $sha.Dispose() }
    return (($bytes | ForEach-Object { '{0:x2}' -f $_ }) -join '')
}

# (W3261) True when a runtime session id is safe to hash: 1 to 64 characters
# of [A-Za-z0-9_.:-], the loop-state charset.
function Test-StrideSessionIdOk {
    param([string]$Id)
    return ($Id -cmatch '^[A-Za-z0-9_.:-]{1,64}\z')
}

# (W3261) The session key: the SHA-256 hex of the runtime session id, never the
# id itself. CLAUDE_SESSION_ID wins; else the hash the stdin-reading Bash path
# left in .stride/.session-key. This path never reads the hook input.
function Get-StrideSessionKey {
    $key = ''
    $envId = [string]$env:CLAUDE_SESSION_ID
    if (Test-StrideSessionIdOk -Id $envId) {
        $key = Get-StrideSha256Hex -Text $envId
    } else {
        $file = Join-Path (Get-StrideDir) '.session-key'
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            try { $key = ([IO.File]::ReadAllText($file) -split "`n")[0] } catch { $key = '' }
            if ($key.EndsWith("`r")) { $key = $key.Substring(0, $key.Length - 1) }
        }
    }
    if ($key -cmatch '^[0-9a-f]{64}\z') { return $key }
    return ''
}

# (W3261) The session-signal body, built by hand in the bash twin's key order.
function New-SessionSignalBody {
    param([string]$Key, [string]$Agent, [string]$Activity, [string]$Version)
    $b = '{"session_key":"' + $Key + '"'
    if ($Agent -cmatch '^[A-Za-z0-9 ._:()/+-]{1,255}\z') { $b += ',"agent_name":"' + $Agent + '"' }
    if ($Activity -ceq 'after_review' -or $Activity -ceq 'after_goal') { $b += ',"activity":"' + $Activity + '"' }
    if ($Version) { $b += ',"client":{"plugin":"stride-copilot","version":"' + $Version + '"}' }
    return ($b + '}')
}

# (W3261) The child half of the session signal. It never writes a stop notice
# and never stops anything: a session has no claim to lose.
function Send-StrideSessionSignal {
    param([string]$Key, [string]$Activity)
    if ($Key -cnotmatch '^[0-9a-f]{64}\z') { return }
    if ($Activity -cne 'after_review' -and $Activity -cne 'after_goal') { $Activity = '' }
    $dir = Get-StrideDir
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $cache = Read-HeartbeatCache
    $body = New-SessionSignalBody -Key $Key -Agent $cache.Agent -Activity $Activity -Version (Get-StridePluginVersion)
    $code = '000'
    $text = ''
    $transport = ''
    try {
        $resp = Invoke-WebRequest -Uri ($auth.Url + '/api/agent_sessions/signal') -Method Post `
            -Headers @{ Authorization = 'Bearer ' + $auth.Token } -ContentType 'application/json' `
            -Body ([Text.Encoding]::UTF8.GetBytes($body)) -UserAgent $script:StrideHeartbeatUa `
            -UseBasicParsing -TimeoutSec 2 -MaximumRedirection 0 -ErrorAction Stop
        $code = ([int]$resp.StatusCode).ToString()
        $content = $resp.Content
        if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
        $text = [string]$content
    } catch {
        $ex = $_.Exception
        $hasResponse = $false
        try {
            if ($ex.PSObject.Properties.Match('Response').Count -gt 0 -and $null -ne $ex.Response) {
                $code = ([int]$ex.Response.StatusCode).ToString()
                $hasResponse = $true
            }
        } catch { }
        if ($hasResponse) {
            try {
                if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                    $text = [string]$_.ErrorDetails.Message
                } elseif ($ex.Response -is [System.Net.WebResponse]) {
                    $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
                    $text = $reader.ReadToEnd()
                }
            } catch { }
        } else {
            $msg = [string]$ex.Message
            $transport = if ($msg -match '(?i)time(d)?[ -]?out|canceled|cancelled') { 'timeout' } else { 'transport' }
        }
    }
    $err = ''
    if ($text -match '"error"\s*:\s*"([a-z_]{1,40})"') { $err = $Matches[1] }
    if ($code -match '^2[0-9][0-9]\z') {
        Remove-Item -Force -LiteralPath (Join-Path $dir '.session-signal-404') -ErrorAction SilentlyContinue
        if ($text -notmatch '"directive"\s*:\s*null') { Write-HeartbeatLog "signal http=$code directive_ignored" }
    } elseif ($code -eq '404') {
        $marker = Join-Path $dir '.session-signal-404'
        if (-not (Test-Path -LiteralPath $marker)) {
            # Through a temp file and a rename, so a planted symlink is replaced.
            try { $null = Write-HeartbeatStamp -Stamp $marker -Value 1 } catch { }
            $e404 = if ($err) { $err } else { 'not_found' }
            Write-HeartbeatLog "signal http=404 error=$e404 (logged once)"
        }
    } elseif ($transport) {
        Write-HeartbeatLog "signal http=000 error=$transport"
    } else {
        $suffix = if ($err) { " error=$err" } else { '' }
        Write-HeartbeatLog "signal http=$code$suffix"
    }
}

# (W3261) Writes $Value to the stamp file through a temp file and a rename;
# $false when it cannot, so the caller sends nothing.
function Write-HeartbeatStamp {
    param([string]$Stamp, [long]$Value)
    $dir = Split-Path -Parent $Stamp
    $tmp = $Stamp + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText($tmp, "$Value`n")
        Move-StrideStateFile -Tmp $tmp -Dest $Stamp
        return $true
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        return $false
    }
}

# (W3261) Starts this script again as a detached child running $ChildArgs.
# (W3273) -Name names its output files, so a step child started beside a
# heartbeat child never shares them.
function Start-HeartbeatChild {
    param([string[]]$ChildArgs, [string]$Name = 'heartbeat-child')
    $dir = Get-StrideDir
    $sp = @{
        FilePath               = (Get-Process -Id $PID).Path
        ArgumentList           = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
            ('"' + $PSCommandPath + '"')) + $ChildArgs
        RedirectStandardOutput = (Join-Path $dir ('.' + $Name + '.out'))
        RedirectStandardError  = (Join-Path $dir ('.' + $Name + '.err'))
    }
    if ($env:OS -eq 'Windows_NT') { $sp.WindowStyle = 'Hidden' }
    # (D602) Start-Process opens these two itself, and would follow a link.
    Remove-StrideLink -Path $sp.RedirectStandardOutput
    Remove-StrideLink -Path $sp.RedirectStandardError
    Start-Process @sp | Out-Null
}

# (W3273) The workflow_steps names a skipped step event may carry: the steps the
# server accepts. after_doing and before_review are hook steps, refused until
# design Phase 8, and one refused event refuses the whole request.
# The reason codes are $script:StrideStepReasonCodes, the D484 guard's list.
$script:StrideStepEventNames = @('explorer', 'planner', 'implementation', 'reviewer')

# (W3273) The first $Max code points of $Text, as the server counts them and as
# jq slices: a surrogate pair is one code point, never split.
function Get-StrideCodePointPrefix {
    param([string]$Text, [int]$Max)
    $n = 0
    $i = 0
    while ($i -lt $Text.Length -and $n -lt $Max) {
        if ([char]::IsHighSurrogate($Text[$i]) -and ($i + 1) -lt $Text.Length -and [char]::IsLowSurrogate($Text[$i + 1])) {
            $i += 2
        } else {
            $i += 1
        }
        $n++
    }
    return $Text.Substring(0, $i)
}

# (W3273) The workflow_steps entries of completion payload file $Path as
# @{ Name; Dispatched; Code; Reason } records, each value $null unless it has
# the right JSON type. PowerShell 7's ConvertFrom-Json turns a string that looks
# like a date into a [datetime], which would change a reason's bytes, so 7 reads
# through System.Text.Json; 5.1's ConvertFrom-Json leaves such strings alone.
function Read-StrideWorkflowSteps {
    param([string]$Path)
    $out = New-Object System.Collections.ArrayList
    $text = [IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))
    if ('System.Text.Json.JsonDocument' -as [type]) {
        $doc = [System.Text.Json.JsonDocument]::Parse($text)
        try {
            $root = $doc.RootElement
            if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return , $out }
            $ws = $null
            $found = $false
            foreach ($p in $root.EnumerateObject()) { if ($p.Name -ceq 'workflow_steps') { $ws = $p.Value; $found = $true } }
            if (-not $found -or $ws.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return , $out }
            foreach ($e in $ws.EnumerateArray()) {
                $rec = @{ IsObject = $false; Name = $null; Dispatched = $null; Code = $null; Reason = $null }
                if ($e.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                    $rec.IsObject = $true
                    foreach ($p in $e.EnumerateObject()) {
                        $k = $p.Value.ValueKind
                        $isStr = ($k -eq [System.Text.Json.JsonValueKind]::String)
                        switch -CaseSensitive ($p.Name) {
                            'name' { $rec.Name = if ($isStr) { $p.Value.GetString() } else { $null } }
                            'dispatched' { $rec.Dispatched = if ($k -eq [System.Text.Json.JsonValueKind]::False) { $false } elseif ($k -eq [System.Text.Json.JsonValueKind]::True) { $true } else { $null } }
                            'reason_code' { $rec.Code = if ($isStr) { $p.Value.GetString() } else { $null } }
                            'reason' { $rec.Reason = if ($isStr) { $p.Value.GetString() } else { $null } }
                        }
                    }
                }
                [void]$out.Add($rec)
            }
        } finally { $doc.Dispose() }
        return , $out
    }
    $obj = $text | ConvertFrom-Json
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return , $out }
    $wsProp = $obj.PSObject.Properties | Where-Object { $_.Name -ceq 'workflow_steps' } | Select-Object -Last 1
    if ($null -eq $wsProp -or $wsProp.Value -isnot [array]) { return , $out }
    foreach ($e in $wsProp.Value) {
        $rec = @{ IsObject = $false; Name = $null; Dispatched = $null; Code = $null; Reason = $null }
        if ($e -is [System.Management.Automation.PSCustomObject]) {
            $rec.IsObject = $true
            foreach ($p in $e.PSObject.Properties) {
                switch -CaseSensitive ($p.Name) {
                    'name' { $rec.Name = if ($p.Value -is [string]) { $p.Value } else { $null } }
                    'dispatched' { $rec.Dispatched = if ($p.Value -is [bool]) { $p.Value } else { $null } }
                    'reason_code' { $rec.Code = if ($p.Value -is [string]) { $p.Value } else { $null } }
                    'reason' { $rec.Reason = if ($p.Value -is [string]) { $p.Value } else { $null } }
                }
            }
        }
        [void]$out.Add($rec)
    }
    return , $out
}

# (W3273) The skipped events for completion payload file $Path, joined by
# commas, or '': the bash twin's stride_step_skipped_events, byte for byte. One
# per workflow_steps entry with dispatched false whose name is an accepted step,
# in payload order, at most 19; keys step, state, reason_code (one of the six
# codes only), reason (a string only, cut by Get-StrideWordCut).
function Get-StrideSkippedStepEvents {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $steps = $null
    try { $steps = Read-StrideWorkflowSteps -Path $Path } catch { return '' }
    $events = New-Object System.Collections.ArrayList
    foreach ($r in $steps) {
        if ($events.Count -ge 19) { break }
        if (-not $r.IsObject -or $r.Dispatched -ne $false -or $null -eq $r.Dispatched) { continue }
        if ($null -eq $r.Name -or -not ($script:StrideStepEventNames -ccontains $r.Name)) { continue }
        $ev = '{"step":"' + $r.Name + '","state":"skipped"'
        if ($null -ne $r.Code -and ($script:StrideStepReasonCodes -ccontains $r.Code)) { $ev += ',"reason_code":"' + $r.Code + '"' }
        if ($null -ne $r.Reason) {
            # (D602) Left out when no whole word fits: half a secret would pass
            # the server's redaction.
            $cut = Get-StrideWordCut -Text $r.Reason
            if ($cut -or -not $r.Reason) { $ev += ',"reason":' + (ConvertTo-StrideJsonString -Text $cut) }
        }
        [void]$events.Add($ev + '}')
    }
    return ($events -join ',')
}

# (W3273) Creates the sent marker for step $Step of task $TaskId, claim
# $ClaimId; $false when it already exists, so of two racing tool calls only one
# sends the step. A planted link counts as existing.
function New-StrideStepMarker {
    param([string]$TaskId, [string]$ClaimId, [string]$Step)
    try {
        $dir = Get-StrideDir
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $m = Join-Path $dir ('.step-sent.' + $TaskId + '.' + $ClaimId + '.' + $Step)
        return (New-StrideStateFile -Path $m)
    } catch { return $false }
}

# (W3273) Posts one step event request: the bash twin's stride_step_post, with
# the same gates in the same order. -Mode bg hands the post to a `step-send`
# child (only the claim, whose events are fixed); otherwise it is posted here,
# bounded by the 2-second limit. Never throws.
# (W3274) -Mark names the sent marker, the step by default; '-' makes none.
# -ChildExtra, an agent step's state and duration ('-' for none), travels to
# the child, which rebuilds the events from them: no free text on a command line.
# (W3280) -Review: a before_review outcome after a needs_review completion,
# which passes the completed-claim gate and whose 409 leaves no stop notice.
function Invoke-StrideStepPost {
    param([string]$Want, [string]$Step, [string]$Events, [string]$Mode, [string]$WantClaim = '',
        [string]$Mark = '', [string[]]$ChildExtra = @(), [switch]$Review)
    $c = Get-StrideStepPair -Want $Want -WantClaim $WantClaim -Review:$Review
    if ($null -eq $c) { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    if (-not $Mark) { $Mark = $Step }
    if ($Mark -cne '-') {
        if (-not (New-StrideStepMarker -TaskId $c.TaskId -ClaimId $c.ClaimId -Step $Mark)) { return }
    }
    if ($Mode -ceq 'bg') {
        # An agent step's child gets output files of its own, so parallel
        # dispatches never share them; a claim pruning removes them.
        $childName = 'step-child'
        if ($ChildExtra.Count -gt 0) { $childName = 'agent-child.' + $Step + '.' + [guid]::NewGuid().ToString('N') }
        Start-HeartbeatChild -ChildArgs (@('step-send', $c.TaskId, $c.ClaimId, $Step) + $ChildExtra) -Name $childName
        return
    }
    # A step post names no agent (the heartbeat already does): it carries the
    # claim id, the events and the plugin version only.
    $body = New-HeartbeatBody -ClaimId $c.ClaimId -Agent '' -Version (Get-StridePluginVersion) -Events $Events
    # (W3280) The foreground posts of one hook run share one 2-second budget:
    # each may take the whole seconds left of it (at most 2), and once less
    # than one second is left the run posts no more steps, as in the bash twin.
    $left = [int][math]::Floor((2000 - $script:StrideActivitySpentMs) / 1000)
    if ($left -gt 2) { $left = 2 }
    Invoke-StrideActivityPost -TaskId $c.TaskId -ClaimId $c.ClaimId -Body $body -Url $auth.Url -Token $auth.Token `
        -Label $Step -NoNotice:$Review -TimeoutSec $left
    $script:StrideActivitySpentMs += $script:StrideLastPostMs
    if ((2000 - $script:StrideActivitySpentMs) -lt 1000) { $script:StrideActivityDown = $true }
}

# (W3280) The gates every step post passes, in the bash twin's
# stride_step_gate order: a .stride.md, no env opt-out, no post earlier in
# this hook run that got no answer or used up the 2-second budget, an env cache with numeric task and claim ids
# matching -Want and -WantClaim when given, a pair no 409 stopped and (unless
# -Review) no completion recorded, no file opt-out, and an auth file with a URL
# and token. Returns the cache's TaskId and ClaimId, or $null. Never throws.
function Get-StrideStepPair {
    param([string]$Want = '', [string]$WantClaim = '', [switch]$Review)
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return $null }
    if (Test-StrideLiveReportingEnvOff) { return $null }
    if ($script:StrideActivityDown) { return $null }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return $null }
    $c = Read-HeartbeatCache
    if ($c.TaskId -notmatch '^[0-9]{1,18}\z' -or $c.ClaimId -notmatch '^[0-9]{1,18}\z') { return $null }
    if ($Want -and $Want -cne $c.TaskId) { return $null }
    if ($WantClaim -and $WantClaim -cne $c.ClaimId) { return $null }
    $dir = Get-StrideDir
    $pair = $c.TaskId + ':' + $c.ClaimId
    $files = @('.heartbeat-stopped', '.heartbeat-completed')
    if ($Review) { $files = @('.heartbeat-stopped') }
    foreach ($f in $files) {
        $pf = Join-Path $dir $f
        if (Test-Path -LiteralPath $pf -PathType Leaf) {
            $seen = ''
            try { $seen = ([IO.File]::ReadAllText($pf) -split "`n")[0] } catch { }
            if ($seen -ceq $pair) { return $null }
        }
    }
    if (Test-StrideLiveReportingFileOff) { return $null }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return $null }
    return $c
}

# (W3273) The `step-send` child: posts the claim step the parent already
# gated and marked. Only the claim travels this way, so no free text is ever
# on a command line. Always returns; never throws.
# (W3274) Or an agent step: explorer, planner or reviewer, state started or
# finished, and a duration of up to 2147483647 ms or '-' for none, each
# checked here again and rebuilt into the event.
function Send-StrideStepChild {
    param([string]$TaskId, [string]$ClaimId, [string]$Step, [string]$State = '', [string]$Dur = '')
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $events = ''
    if ($Step -ceq 'claim') {
        $events = '{"step":"claim","state":"finished"}'
    } elseif (@('explorer', 'planner', 'reviewer') -ccontains $Step -and @('started', 'finished') -ccontains $State) {
        $ms = ''
        if ($Dur -cne '-') {
            if ($Dur -cnotmatch '^[0-9]{1,10}\z' -or [long]$Dur -gt 2147483647) { return }
            $ms = [string][long]$Dur
        }
        if ($State -ceq 'started' -and $ms) { return }
        $events = New-StrideAgentStepEvent -Step $Step -State $State -DurationMs $ms
    } else { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $body = New-HeartbeatBody -ClaimId $ClaimId -Agent '' -Version (Get-StridePluginVersion) `
        -Events $events
    Invoke-StrideActivityPost -TaskId $TaskId -ClaimId $ClaimId -Body $body -Url $auth.Url -Token $auth.Token -Label $Step
}

# (W3273) After a successful claim: {step: claim, state: finished}, in the
# background. Sent markers of any other task:claim pair are removed first.
# (W3274) So are the dispatch stamps of any other pair, and every agent step
# child's output files.
function Invoke-StrideStepClaim {
    param([string]$TaskId, [string]$ClaimId)
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $dir = Get-StrideDir
    if (Test-Path -LiteralPath $dir -PathType Container) {
        $keep = '.step-sent.' + $TaskId + '.' + $ClaimId + '.'
        foreach ($m in [IO.Directory]::GetFiles($dir, '.step-sent.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith($keep, [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
        $keepStamp = '.agent-step.' + $TaskId + '.' + $ClaimId + '.'
        foreach ($m in [IO.Directory]::GetFiles($dir, '.agent-step.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith($keepStamp, [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
        # (W3283) And the hook outcome attempt files of any other pair, so a new
        # claim counts its attempts from 1 again.
        $keepAttempt = '.hook-attempt.' + $TaskId + '.' + $ClaimId + '.'
        foreach ($m in [IO.Directory]::GetFiles($dir, '.hook-attempt.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith($keepAttempt, [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
        foreach ($m in [IO.Directory]::GetFiles($dir, '.agent-child.*')) {
            Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
        }
        # (W3378) And its waiting records, with every worker's output files.
        $waitPair = $TaskId + '.' + $ClaimId
        foreach ($m in [IO.Directory]::GetFiles($dir, '.user-wait*')) {
            $n = [IO.Path]::GetFileName($m)
            if ($n.StartsWith('.user-wait.' + $waitPair + '.', [StringComparison]::Ordinal)) { continue }
            if (@(('.user-wait-on.' + $waitPair), ('.user-wait-lock.' + $waitPair), ('.user-wait-refused.' + $waitPair)) -ccontains $n) { continue }
            Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
        }
        foreach ($m in [IO.Directory]::GetFiles($dir, '.turn-wait.*')) {
            if (-not ([IO.Path]::GetFileName($m)).StartsWith('.turn-wait.' + $waitPair + '.', [StringComparison]::Ordinal)) {
                Remove-Item -Force -LiteralPath $m -ErrorAction SilentlyContinue
            }
        }
    }
    Invoke-StrideStepPost -Want $TaskId -Step 'claim' -Events '{"step":"claim","state":"finished"}' -Mode 'bg' -WantClaim $ClaimId
}

# (W3273) Just before a completion goes out, once after_doing passed: complete
# started and the skipped events from payload file $PayloadFile, in one
# request, in the foreground so it lands while the claim is still held.
function Invoke-StrideStepComplete {
    param([string]$TaskId, [string]$PayloadFile)
    # A completion URL with no numeric task id (an identifier or a variable)
    # cannot be matched to the cached claim, so it sends nothing.
    if ($TaskId -cnotmatch '^[0-9]+$') { return }
    $events = '{"step":"complete","state":"started"}'
    $skipped = Get-StrideSkippedStepEvents -Path $PayloadFile
    if ($skipped) { $events += ',' + $skipped }
    Invoke-StrideStepPost -Want $TaskId -Step 'complete' -Events $events -Mode 'fg'
}

# A duration as the server takes it: a whole number from 0 to 2147483647.
function ConvertTo-StrideOutcomeMs {
    param($Value)
    $v = [string]$Value
    if ($v -cnotmatch '^[0-9]+\z') { return '0' }
    $v = $v.TrimStart('0')
    if (-not $v) { return '0' }
    if ($v.Length -gt 10 -or [long]$v -gt 2147483647) { return '2147483647' }
    return $v
}

# A failing command or a skip reason as an event sends it, the bash twin's
# word_cut: a text over 200 code points keeps its first 200 back to the end of the last whole
# word in them (a word being a run with no space, tab, CR or LF), so a token
# straddling the cut is dropped whole rather than sent in part, where the
# server's redaction could no longer recognise it. '' when no whole word is left.
function Get-StrideWordCut {
    param([string]$Text)
    $p = Get-StrideCodePointPrefix -Text $Text -Max 200
    if ($p.Length -lt $Text.Length) {
        if ($Text.Substring($p.Length, 1) -cnotmatch '^[ \t\r\n]') { $p = $p -creplace '[^ \t\r\n]+\z', '' }
        $p = $p -creplace '[ \t\r\n]+\z', ''
    }
    return $p
}

# One outcome event, keys in the bash twin's fixed order: step, state,
# attempt, duration_ms, reason_code, failed_command.
function New-StrideHookOutcomeEvent {
    param([string]$Step, [string]$State, [string]$Attempt, $DurationMs = 0, [bool]$TimedOut = $false,
        [string]$Command = '')
    $ev = '{"step":"' + $Step + '","state":"' + $State + '","attempt":' + $Attempt
    if ($State -cne 'started') { $ev += ',"duration_ms":' + (ConvertTo-StrideOutcomeMs -Value $DurationMs) }
    if ($State -ceq 'failed') {
        if ($TimedOut) { $ev += ',"reason_code":"timed_out"' }
        $cut = ''
        if ($Command) { $cut = Get-StrideWordCut -Text $Command }
        if ($cut) { $ev += ',"failed_command":' + (ConvertTo-StrideJsonString $cut) }
    }
    return $ev + '}'
}

# The next attempt number for hook $Hook of the pair: the first n from 1 whose
# .stride/.hook-attempt.<task>.<claim>.<hook>.<n> this call creates
# (CreateNew, so racing runs get different numbers). '' when .stride/ is
# unusable, and then nothing is posted.
function New-StrideHookAttempt {
    param([string]$TaskId, [string]$ClaimId, [string]$Hook)
    $dir = Get-StrideDir
    try { New-Item -ItemType Directory -Force -Path $dir | Out-Null } catch { return '' }
    for ($n = 1; $n -le 999; $n++) {
        $f = Join-Path $dir ('.hook-attempt.' + $TaskId + '.' + $ClaimId + '.' + $Hook + '.' + $n)
        if (New-StrideStateFile -Path $f) { return [string]$n }
        if (-not (Test-Path -LiteralPath $f) -and -not (Test-StrideLink -Path $f)) { return '' }
    }
    return ''
}

# Before section $Section's first command: decides whether this run reports,
# takes the attempt number and posts started.
function Start-StrideHookOutcome {
    param([string]$Section)
    $script:StrideOutcome = $null
    if ($HookName -cne $Section) { return }
    if ($null -eq $StrideRoute -or $StrideRoute.Endpoint -cne 'complete') { return }
    $want = ''
    $review = $false
    if ($Phase -ceq 'pre' -and $Section -ceq 'after_doing') {
        $want = [string]$StrideRoute.TaskId
    } elseif ($Phase -ceq 'post' -and $Section -ceq 'before_review') {
        $want = [string]$script:StrideReviewHeldTid
        $review = $true
    } else { return }
    if ($want -cnotmatch '^[0-9]+\z') { return }
    $c = Get-StrideStepPair -Want $want -Review:$review
    if ($null -eq $c) { return }
    $attempt = New-StrideHookAttempt -TaskId $c.TaskId -ClaimId $c.ClaimId -Hook $Section
    if (-not $attempt) { return }
    $script:StrideOutcome = @{ Step = $Section; TaskId = $c.TaskId; ClaimId = $c.ClaimId; Attempt = $attempt; Review = $review }
    $ev = New-StrideHookOutcomeEvent -Step $Section -State 'started' -Attempt $attempt
    Invoke-StrideStepPost -Want $c.TaskId -Step $Section -Events $ev -Mode 'fg' -WantClaim $c.ClaimId -Mark '-' -Review:$review
}

# After section $Section ended: finished, or with -Failed, failed with the
# budget flag and the command. Only the run Start-StrideHookOutcome began
# reports, once.
function Complete-StrideHookOutcome {
    param([string]$Section, $DurationMs, [switch]$Failed, [bool]$TimedOut = $false, [string]$Command = '')
    $o = $script:StrideOutcome
    if ($null -eq $o -or $o.Step -cne $Section) { return }
    $script:StrideOutcome = $null
    if ($Failed) {
        $ev = New-StrideHookOutcomeEvent -Step $Section -State 'failed' -Attempt $o.Attempt -DurationMs $DurationMs `
            -TimedOut $TimedOut -Command $Command
    } else {
        $ev = New-StrideHookOutcomeEvent -Step $Section -State 'finished' -Attempt $o.Attempt -DurationMs $DurationMs
    }
    Invoke-StrideStepPost -Want $o.TaskId -Step $Section -Events $ev -Mode 'fg' -WantClaim $o.ClaimId -Mark '-' -Review:$o.Review
}

# --- (W3274) Explorer, planner and reviewer step events ----------------------
# The bash twin's stride_agent_step_main, gate for gate and byte for byte.
# While a task is claimed, a subagent type of stride:task-explorer, the generic
# Plan (the planner) or stride:task-reviewer posts {step, state: started} before
# its work and {state: finished, duration_ms} after it. Any other type, or no
# claimed task, posts nothing. stride runs this from the Agent tool's hooks;
# (W3283) this port registers none and reaches it through the `step` phase
# below, which the workflow skills run.
#
# This path reads stdin, which carries the Agent tool's prompt and description:
# it takes only tool_input.subagent_type and the top-level tool_use_id, each
# only as a string in its charset, and nothing else leaves the parser.
# tool_use_id is only a local file key: it is never sent.

# The step a subagent type reports, or '' for any other type: exact,
# case-sensitive matches only.
function Get-StrideAgentStepName {
    param([string]$Type)
    switch -CaseSensitive ($Type) {
        'stride:task-explorer' { return 'explorer' }
        'Plan' { return 'planner' }
        'stride:task-reviewer' { return 'reviewer' }
    }
    return ''
}

# One agent step event, the bash twin's stride_agent_step_events: step,
# state, and duration_ms only when given.
function New-StrideAgentStepEvent {
    param([string]$Step, [string]$State, [string]$DurationMs = '')
    $ev = '{"step":"' + $Step + '","state":"' + $State + '"'
    if ($DurationMs) { $ev += ',"duration_ms":' + $DurationMs }
    return $ev + '}'
}

# @{ Type; Key } from hook input text $Text, each '' unless it is a string in
# its charset. PowerShell 7 reads through System.Text.Json, so a string that
# looks like a date stays a string, as jq reads it; 5.1's ConvertFrom-Json
# leaves such strings alone.
function Read-StrideAgentStepInput {
    param([string]$Text)
    $r = @{ Type = ''; Key = '' }
    $type = $null
    $key = $null
    if ('System.Text.Json.JsonDocument' -as [type]) {
        $doc = [System.Text.Json.JsonDocument]::Parse($Text)
        try {
            $root = $doc.RootElement
            if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $r }
            foreach ($p in $root.EnumerateObject()) {
                if ($p.Name -ceq 'tool_use_id') {
                    $key = if ($p.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $p.Value.GetString() } else { $null }
                } elseif ($p.Name -ceq 'tool_input') {
                    $type = $null
                    if ($p.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                        foreach ($q in $p.Value.EnumerateObject()) {
                            if ($q.Name -ceq 'subagent_type') {
                                $type = if ($q.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $q.Value.GetString() } else { $null }
                            }
                        }
                    }
                }
            }
        } finally { $doc.Dispose() }
    } else {
        $obj = $Text | ConvertFrom-Json
        if ($obj -isnot [System.Management.Automation.PSCustomObject]) { return $r }
        $kp = $obj.PSObject.Properties | Where-Object { $_.Name -ceq 'tool_use_id' } | Select-Object -Last 1
        if ($null -ne $kp -and $kp.Value -is [string]) { $key = $kp.Value }
        $tp = $obj.PSObject.Properties | Where-Object { $_.Name -ceq 'tool_input' } | Select-Object -Last 1
        if ($null -ne $tp -and $tp.Value -is [System.Management.Automation.PSCustomObject]) {
            $sp = $tp.Value.PSObject.Properties | Where-Object { $_.Name -ceq 'subagent_type' } | Select-Object -Last 1
            if ($null -ne $sp -and $sp.Value -is [string]) { $type = $sp.Value }
        }
    }
    if ($type -is [string] -and $type -cmatch '^[A-Za-z0-9:_.-]{1,64}\z') { $r.Type = $type }
    if ($key -is [string] -and $key -cmatch '^[A-Za-z0-9_-]{1,64}\z') { $r.Key = $key }
    return $r
}

# -Mode pre or post. Every cheap gate runs before stdin is read; Invoke-
# StrideStepPost then applies all of its own gates again. Never throws.
function Invoke-StrideAgentStep {
    param([string]$Mode, [string]$InputText = '')
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return }
    if (Test-StrideLiveReportingEnvOff) { return }
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return }
    $c = Read-HeartbeatCache
    if ($c.TaskId -notmatch '^[0-9]{1,18}\z' -or $c.ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $dir = Get-StrideDir
    $pair = $c.TaskId + ':' + $c.ClaimId
    foreach ($f in @('.heartbeat-stopped', '.heartbeat-completed')) {
        $pf = Join-Path $dir $f
        if (Test-Path -LiteralPath $pf -PathType Leaf) {
            $seen = ''
            try { $seen = ([IO.File]::ReadAllText($pf) -split "`n")[0] } catch { }
            if ($seen -ceq $pair) { return }
        }
    }
    if (Test-StrideLiveReportingFileOff) { return }
    # (W3283) The `step` phase hands the input over, so stdin is not read then.
    $text = $InputText
    if (-not $text) {
        if (-not [Console]::IsInputRedirected) { return }
        try {
            $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
            $text = $reader.ReadToEnd()
        } catch { return }
    }
    if (-not $text) { return }
    $in = $null
    try { $in = Read-StrideAgentStepInput -Text $text } catch { return }
    $text = $null
    $step = Get-StrideAgentStepName -Type $in.Type
    if (-not $step) { return }
    $key = if ($in.Key) { $in.Key } else { '_' }
    $stamp = Join-Path $dir ('.agent-step.' + $c.TaskId + '.' + $c.ClaimId + '.' + $step + '.' + $key)
    if ($Mode -ceq 'pre') {
        # The start stamp, written before the post. Without a tool_use_id the
        # last start wins and no sent marker is made.
        [void](Write-HeartbeatStamp -Stamp $stamp -Value ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()))
        $mark = if ($key -ceq '_') { '-' } else { $step + '-s-' + $key }
        Invoke-StrideStepPost -Want $c.TaskId -Step $step -Events (New-StrideAgentStepEvent -Step $step -State 'started') `
            -Mode 'bg' -WantClaim $c.ClaimId -Mark $mark -ChildExtra @('started', '-')
        return
    }
    # Take the stamp with a rename, so of two racing posts only one reads it.
    $start = ''
    try {
        $it = Get-Item -LiteralPath $stamp -Force -ErrorAction Stop
        if (-not ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -and -not $it.PSIsContainer) {
            $taken = $stamp + '.taken.' + $PID
            [IO.File]::Move($stamp, $taken)
            try { $start = ([IO.File]::ReadAllText($taken) -split "`n")[0] } catch { $start = '' }
            Remove-Item -Force -LiteralPath $taken -ErrorAction SilentlyContinue
        }
    } catch { $start = '' }
    $start = $start.TrimEnd("`r")
    $dur = ''
    if ($start -cmatch '^[0-9]{1,15}\z') {
        # The server takes 0..2147483647: a clock step back reads 0.
        $d = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - [long]$start
        if ($d -lt 0) { $d = 0 }
        if ($d -gt 2147483647) { $d = 2147483647 }
        $dur = [string]$d
    }
    # No start stamp (a lost PreToolUse): finished with no duration.
    $mark = if ($key -ceq '_') { '-' } else { $step + '-f-' + $key }
    $childDur = if ($dur) { $dur } else { '-' }
    Invoke-StrideStepPost -Want $c.TaskId -Step $step -Events (New-StrideAgentStepEvent -Step $step -State 'finished' -DurationMs $dur) `
        -Mode 'bg' -WantClaim $c.ClaimId -Mark $mark -ChildExtra @('finished', $childDur)
}

# The foreground half: decide, stamp, spawn the child, return. -Activity, the
# hook section running now, is passed only by the between-commands call; the
# `heartbeat` phases pass none, so an inherited HOOK_NAME never names one.
function Invoke-StrideHeartbeat {
    param([string]$Activity = '')
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return }
    if (Test-StrideLiveReportingEnvOff) { return }
    $dir = Get-StrideDir
    $stamp = Join-Path $dir '.heartbeat-last'
    $sstamp = Join-Path $dir '.session-signal-last'
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not (Test-HeartbeatDue -Stamp $stamp -Now $now) -and -not (Test-HeartbeatDue -Stamp $sstamp -Now $now)) { return }
    $c = Read-HeartbeatCache
    # (W3261) The no-claim rule, as in the bash twin.
    $claimed = ($c.TaskId -match '^[0-9]{1,18}\z' -and $c.ClaimId -match '^[0-9]{1,18}\z')
    if ($claimed) {
        $pair = $c.TaskId + ':' + $c.ClaimId
        foreach ($f in @('.heartbeat-stopped', '.heartbeat-completed')) {
            $pf = Join-Path $dir $f
            if (Test-Path -LiteralPath $pf -PathType Leaf) {
                $seen = ''
                try { $seen = ([IO.File]::ReadAllText($pf) -split "`n")[0] } catch { }
                if ($seen -eq $pair) { $claimed = $false }
            }
        }
    }
    if ($claimed) {
        if (-not (Test-HeartbeatDue -Stamp $stamp -Now $now)) { return }
        if (Test-StrideLiveReportingFileOff) { return }
        $auth = Read-HeartbeatAuth
        if (-not $auth.Url -or -not $auth.Token) { return }
        # Stamp BEFORE sending, and send nothing when the stamp cannot be written.
        if (-not (Write-HeartbeatStamp -Stamp $stamp -Value $now)) { return }
        Start-HeartbeatChild -ChildArgs @('heartbeat-send', $c.TaskId, $c.ClaimId)
        return
    }
    # (W3261) No claim: the session signal, at most once a minute.
    if (-not (Test-HeartbeatDue -Stamp $sstamp -Now $now)) { return }
    if (Test-StrideLiveReportingFileOff) { return }
    $auth = Read-HeartbeatAuth
    if (-not $auth.Url -or -not $auth.Token) { return }
    $key = Get-StrideSessionKey
    if (-not $key) { return }
    $act = 'none'
    if ($Activity -ceq 'after_review' -or $Activity -ceq 'after_goal') { $act = $Activity }
    if (-not (Write-HeartbeatStamp -Stamp $sstamp -Value $now)) { return }
    Start-HeartbeatChild -ChildArgs @('session-signal-send', $key, $act)
}

# (W3189) PostToolUse runs `heartbeat-post`, the only phase that delivers a
# stop notice; PreToolUse runs `heartbeat`.
if ($Phase -eq 'heartbeat-post') {
    try { Invoke-HeartbeatNoticeDelivery } catch { }
    try { Invoke-StrideHeartbeat } catch { }
    exit 0
}
if ($Phase -eq 'heartbeat') {
    try { Invoke-StrideHeartbeat } catch { }
    exit 0
}

# --- (W3390) The waiting signal, a port of stride W3378 ----------------------
# The bash twin's stride_user_wait_*, with the same files and the same bytes;
# the design is described there. `user-wait <event>` runs when Copilot CLI asks
# the user something and `user-wait-end <event>` on the events that mean the
# asking agent went on. Each changes small files under .stride/ and starts a
# `user-wait-sync` child, which posts the difference between the open prompts
# and what the server was told, under a lock. (W3408) `user-wait-stop Stop` runs
# when the main agent's turn ends, which is a question 15 seconds later.
#
# Only the notification type, whether the tool is ask_user or left something
# running, why the turn ended and the agent id leave the parser. Never prints: Copilot hands a hook's output to the model.

# The first line of a plain file, or ''.
function Read-StrideUserWaitFile {
    param([string]$Path)
    try {
        $it = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($it.PSIsContainer -or ($it.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return '' }
        return ([IO.File]::ReadAllText($Path) -split "`n")[0].TrimEnd("`r")
    } catch { return '' }
}

# Writes one line through a temp file and a rename; $false when it cannot.
function Write-StrideUserWaitFile {
    param([string]$Path, [string]$Text)
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
        [IO.File]::WriteAllText($tmp, "$Text`n")
        Move-StrideStateFile -Tmp $tmp -Dest $Path
        return $true
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        return $false
    }
}

# The agents (main or sub-<id>) with a prompt open under -Prefix, and turn when
# the main agent's turn ended. A name with a
# dot after the prefix is a temp file still being written.
function Get-StrideUserWaitAgents {
    param([string]$Dir, [string]$Prefix)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
    foreach ($f in [IO.Directory]::GetFiles($Dir, $Prefix + '*')) {
        $n = [IO.Path]::GetFileName($f)
        if (-not $n.StartsWith($Prefix, [StringComparison]::Ordinal)) { continue }
        $a = $n.Substring($Prefix.Length)
        if ($a -ceq 'main' -or $a -ceq 'turn' -or $a -cmatch '^sub-[A-Za-z0-9_-]{1,64}\z') { $a }
    }
}

# Seconds after the end of a turn before it counts as a wait; the tests shorten it.
function Get-StrideTurnWaitSecs {
    if ([string]$env:STRIDE_TURN_WAIT_SECS -cmatch '^([1-9]|1[0-5])\z') { return [int]$env:STRIDE_TURN_WAIT_SECS }
    return 15
}

# True when the turn's record counts: it is old enough, the Stop gate has refused
# nothing since, and nothing the agent started still works. The bash twin
# says why no line and the same line are no refusal.
function Test-StrideTurnWaitCounts {
    param([string]$Dir, [string]$Path)
    $l = Read-StrideUserWaitFile -Path $Path
    if ($l -cnotmatch '^([1-9][0-9]{0,11}) (.*)\z') { return $false }
    $at = [long]$Matches[1]
    $was = [string]$Matches[2]
    if (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $at) -lt (Get-StrideTurnWaitSecs)) { return $false }
    $gate = Read-StrideUserWaitFile -Path (Join-Path $Dir '.stop-gate-blocks')
    if ($gate -and $gate -cne $was) { return $false }
    $works = [IO.Path]::GetFileName($Path) -creplace '^\.user-wait\.(.*)turn\z', '.turn-wait.$1'
    return ([IO.Directory]::GetFiles($Dir, $works + '*').Count -eq 0)
}

# question when any open prompt is one, else permission, or '' with none open.
function Get-StrideUserWaitKind {
    param([string]$Dir, [string]$Prefix)
    $want = ''
    foreach ($a in @(Get-StrideUserWaitAgents -Dir $Dir -Prefix $Prefix)) {
        if ($a -ceq 'turn') {
            if (Test-StrideTurnWaitCounts -Dir $Dir -Path (Join-Path $Dir ($Prefix + $a))) { return 'question' }
            continue
        }
        $k = Read-StrideUserWaitFile -Path (Join-Path $Dir ($Prefix + $a))
        if ($k -ceq 'question') { return 'question' }
        if ($k -ceq 'permission') { $want = 'permission' }
    }
    return $want
}

function Remove-StrideUserWaitRecords {
    param([string]$Dir, [string]$Prefix)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
    foreach ($f in [IO.Directory]::GetFiles($Dir, $Prefix + '*')) {
        if (([IO.Path]::GetFileName($f)).StartsWith($Prefix, [StringComparison]::Ordinal)) {
            Remove-Item -Force -LiteralPath $f -ErrorAction SilentlyContinue
        }
    }
}

# Takes the lock file, waiting up to 30 seconds. A holder makes one post of at
# most 2 seconds, so an owner unchanged for 5 is dead.
function Lock-StrideUserWait {
    param([string]$Path, [string]$Me)
    $prev = ''
    $same = 0
    for ($i = 0; $i -lt 150; $i++) {
        Remove-StrideLink -Path $Path
        try {
            $fs = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try {
                $b = [Text.Encoding]::ASCII.GetBytes("$Me`n")
                $fs.Write($b, 0, $b.Length)
            } finally { $fs.Dispose() }
            return $true
        } catch { }
        $seen = Read-StrideUserWaitFile -Path $Path
        if ($seen -ceq $prev) { $same++ } else { $prev = $seen; $same = 0 }
        if ($same -ge 25) {
            try { [IO.File]::Delete($Path) } catch { return $false }
            $same = 0
        }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

# The `user-wait-sync` child: posts what the server has not been told yet.
function Sync-StrideUserWait {
    param([string]$TaskId, [string]$ClaimId, [string]$Delay = '0')
    if ($TaskId -notmatch '^[0-9]{1,18}\z' -or $ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $dir = Get-StrideDir
    $pair = $TaskId + '.' + $ClaimId
    $prefix = '.user-wait.' + $pair + '.'
    $on = Join-Path $dir ('.user-wait-on.' + $pair)
    $lock = Join-Path $dir ('.user-wait-lock.' + $pair)
    $refused = Join-Path $dir ('.user-wait-refused.' + $pair)
    if ($Delay -cmatch '^([1-9]|1[0-5])\z') { Start-Sleep -Seconds ([int]$Delay) }
    # The folder may have become a link meanwhile.
    if (-not (Test-StrideDirOk)) { return }
    $me = [string]$PID + '.' + [guid]::NewGuid().ToString('N')
    if (-not (Lock-StrideUserWait -Path $lock -Me $me)) { return }
    try {
        $want = Get-StrideUserWaitKind -Dir $dir -Prefix $prefix
        $was = Read-StrideUserWaitFile -Path $on
        if ($want -cne $was -and -not (Test-Path -LiteralPath $refused)) {
            $ev = '{"step":"user_wait","state":"finished"}'
            if ($want) { $ev = '{"step":"user_wait","state":"started","kind":"' + $want + '"}' }
            # A start is noted before it goes out: one that got no answer may
            # still have arrived, so its end must be sent too.
            if (-not $want -or (Write-StrideUserWaitFile -Path $on -Text $want)) {
                $script:StrideLastPostCode = ''
                Invoke-StrideStepPost -Want $TaskId -Step 'user_wait' -Events $ev -Mode 'fg' -WantClaim $ClaimId -Mark '-'
                $code = $script:StrideLastPostCode
                if ($code -ceq '404' -or $code -ceq '422') {
                    # A server that does not know the signal. The heartbeats go on.
                    [void](Write-StrideUserWaitFile -Path $refused -Text '1')
                    Remove-StrideUserWaitRecords -Dir $dir -Prefix $prefix
                    Remove-Item -Force -LiteralPath $on -ErrorAction SilentlyContinue
                } elseif (-not $want -and $code -cmatch '^[0-9]{3}\z' -and $code -cnotmatch '^(000|429|5[0-9][0-9])\z') {
                    # With no answer an end is tried again at the next ending event.
                    Remove-Item -Force -LiteralPath $on -ErrorAction SilentlyContinue
                }
            }
        }
    } finally {
        if ((Read-StrideUserWaitFile -Path $lock) -ceq $me) { Remove-Item -Force -LiteralPath $lock -ErrorAction SilentlyContinue }
    }
}

# @{ Type; Tool; Turn; Agent } from hook input text, each field in either spelling;
# snake_case wins unless it is null. Type is the kind a notification reports,
# shell or agent for one that says such work is over, or ''. Tool is question,
# other or ''. Turn is end when the turn ended by itself. Agent is '' for an id outside its charset.
function Read-StrideUserWaitInput {
    param([string]$Text)
    $names = @('notification_type', 'notificationType', 'tool_name', 'toolName', 'agent_id', 'agentId', 'stop_reason', 'stopReason')
    $v = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    if ('System.Text.Json.JsonDocument' -as [type]) {
        $kinds = [System.Text.Json.JsonValueKind]
        $doc = [System.Text.Json.JsonDocument]::Parse($Text)
        try {
            if ($doc.RootElement.ValueKind -ne $kinds::Object) { return $null }
            foreach ($p in $doc.RootElement.EnumerateObject()) {
                if ($names -cnotcontains $p.Name) { continue }
                # Anything but a string or null is a value that cannot be used.
                if ($p.Value.ValueKind -eq $kinds::String) { $v[$p.Name] = $p.Value.GetString() }
                elseif ($p.Value.ValueKind -eq $kinds::Null) { $v[$p.Name] = $null }
                else { $v[$p.Name] = '' }
            }
        } finally { $doc.Dispose() }
    } else {
        $obj = $Text | ConvertFrom-Json
        if ($obj -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        foreach ($p in $obj.PSObject.Properties) {
            if ($names -cnotcontains $p.Name) { continue }
            $v[$p.Name] = if ($null -eq $p.Value -or $p.Value -is [string]) { $p.Value } else { '' }
        }
    }
    $got = @($null, $null, $null, $null)
    for ($i = 0; $i -lt 8; $i++) {
        $k = [int][Math]::Floor($i / 2)
        if ($null -eq $got[$k] -and $v.ContainsKey($names[$i])) { $got[$k] = $v[$names[$i]] }
    }
    $r = @{ Type = ''; Tool = ''; Turn = ''; Agent = 'main' }
    if ($got[0] -ceq 'permission_prompt') { $r.Type = 'permission' } elseif ($got[0] -ceq 'elicitation_dialog') { $r.Type = 'question' }
    elseif (@('shell_completed', 'shell_detached_completed') -ccontains $got[0]) { $r.Type = 'shell' }
    elseif (@('agent_completed', 'agent_idle') -ccontains $got[0]) { $r.Type = 'agent' }
    if ($got[3] -ceq 'end_turn') { $r.Turn = 'end' }
    if ($got[1] -ceq 'ask_user' -or $got[1] -ceq 'AskUserQuestion') { $r.Tool = 'question' } elseif ($got[1]) { $r.Tool = 'other' }
    if ($null -ne $got[2]) { $r.Agent = if ($got[2] -cmatch '^[A-Za-z0-9_-]{1,64}\z') { 'sub-' + $got[2] } else { '' } }
    return $r
}

# The first of -Names that -Object has with a value; strict mode refuses a
# property that is not there.
function Get-StrideUserWaitField {
    param($Object, [string[]]$Names)
    if ($Object -isnot [System.Management.Automation.PSCustomObject]) { return $null }
    foreach ($n in $Names) {
        $f = $Object.PSObject.Properties[$n]
        if ($null -ne $f -and $null -ne $f.Value) { return $f.Value }
    }
    return $null
}

# What a finished tool call leaves running: shell, agent, kept for a command with
# a line that ends in &, or ''. A task's result, a subagent's text, is not read. No part of the command or its output is kept.
function Get-StrideUserWaitLeft {
    param([string]$Text)
    try { $o = $Text | ConvertFrom-Json } catch { return 'kept' }
    $tool = Get-StrideUserWaitField $o @('tool_name', 'toolName')
    $shell = @('bash', 'Bash', 'powershell', 'PowerShell') -ccontains $tool
    if (-not $shell -and @('task', 'Task', 'agent', 'Agent') -cnotcontains $tool) { return '' }
    $in = Get-StrideUserWaitField $o @('tool_input', 'toolArgs')
    if ($in -is [string]) { try { $in = $in | ConvertFrom-Json } catch { $in = $null } }
    $mode = Get-StrideUserWaitField $in @('mode')
    if ($shell) {
        $cmd = Get-StrideUserWaitField $in @('command')
        if ($cmd -is [string] -and $cmd -cmatch '[^&]&[ \t]*(\n|\z)') { return 'kept' }
        $res = Get-StrideUserWaitField $o @('tool_result', 'toolResult', 'tool_response')
        if ($res -isnot [string]) { $res = Get-StrideUserWaitField $res @('text_result_for_llm', 'textResultForLlm', 'stdout') }
        $said = $res -is [string] -and $res -match '(\A|\n)<(command|shell) [^\n]{0,120}(still running|(in|to) (the )?background)'
        if ($mode -ceq 'async' -or $true -ceq (Get-StrideUserWaitField $in @('detach')) -or $said) { return 'shell' }
        return ''
    }
    if ($mode -ceq 'background' -or $true -ceq (Get-StrideUserWaitField $in @('run_in_background'))) { return 'agent' }
    return ''
}

# True when the record was opened less than 2 seconds ago, counted in whole
# seconds; the bash twin says why. One with no readable time counts as old.
function Test-StrideUserWaitFresh {
    param([string]$Path)
    try {
        $at = ([IO.File]::ReadAllText($Path) -split "`n")[1].TrimEnd("`r")
        if ($at -cnotmatch '^[0-9]{1,12}\z') { return $false }
        $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$at
        return ($age -ge 0 -and $age -lt 2)
    } catch { return $false }
}

function Start-StrideUserWaitSync {
    param([string]$TaskId, [string]$ClaimId, [string]$Delay)
    # Output files of its own, so parallel workers never share them. Those of
    # earlier workers go first; Windows keeps the ones still in use.
    Remove-StrideUserWaitRecords -Dir (Get-StrideDir) -Prefix '.user-wait-child.'
    Start-HeartbeatChild -ChildArgs @('user-wait-sync', $TaskId, $ClaimId, $Delay) `
        -Name ('user-wait-child.' + [guid]::NewGuid().ToString('N'))
}

# -Mode start, end or stop, -EventName the event, -InputText the hook input. Never
# throws past the dispatch.
function Invoke-StrideUserWait {
    param([string]$Mode, [string]$EventName, [string]$InputText)
    $events = @('Notification', 'SubagentStart', 'PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'Stop', 'SubagentStop', 'UserPromptSubmit', 'SessionEnd')
    if ($Mode -ceq 'start') { $events = @('Notification', 'PreToolUse') }
    if ($Mode -ceq 'stop') { $events = @('Stop') }
    if ($events -cnotcontains $EventName) { return }
    $dir = Get-StrideDir
    $gate = ''
    $at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    # Before the gate, which runs after this hook and may refuse the stop.
    if ($Mode -ceq 'stop') { $gate = Read-StrideUserWaitFile -Path (Join-Path $dir '.stop-gate-blocks') }
    $c = Get-StrideStepPair
    if ($null -eq $c) {
        # The claim ended or reporting is off: forget the wait, send nothing.
        if ($Mode -cne 'start') {
            Remove-StrideUserWaitRecords -Dir $dir -Prefix '.user-wait.'
            Remove-StrideUserWaitRecords -Dir $dir -Prefix '.user-wait-on.'
            Remove-StrideUserWaitRecords -Dir $dir -Prefix '.turn-wait.'
        }
        return
    }
    $pair = $c.TaskId + '.' + $c.ClaimId
    $prefix = '.user-wait.' + $pair + '.'
    $works = '.turn-wait.' + $pair + '.'
    $turn = Join-Path $dir ($prefix + 'turn')
    $on = Join-Path $dir ('.user-wait-on.' + $pair)
    if ($Mode -ceq 'start' -and (Test-Path -LiteralPath (Join-Path $dir ('.user-wait-refused.' + $pair)))) { return }
    $in = Read-StrideUserWaitInput -Text $InputText
    if ($null -eq $in -or -not $in.Agent) { return }
    $mine = Join-Path $dir ($prefix + $in.Agent)
    if ($Mode -ceq 'start') {
        $kind = if ($EventName -ceq 'Notification') { if (@('permission', 'question') -ccontains $in.Type) { $in.Type } else { '' } } elseif ($in.Tool -ceq 'question') { 'question' } else { '' }
        if (-not $kind) { return }
        if (-not (Write-StrideUserWaitFile -Path $mine -Text ($kind + "`n" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()))) { return }
        # A second later, so a question answered, or a turn that ends, at once
        # is not shown. A quick yes to a permission prompt is.
        Start-StrideUserWaitSync -TaskId $c.TaskId -ClaimId $c.ClaimId -Delay '1'
        return
    }
    $gone = $false
    # What works now, for the end of the main agent's turn; the bash twin says
    # what each host event can show.
    $helper = if ($in.Agent -cne 'main') { Join-Path $dir ($works + 'helper-' + $in.Agent.Substring(4)) } else { '' }
    if ($helper -and ($EventName -ceq 'SubagentStart' -or $EventName -ceq 'PreToolUse')) {
        if (-not (Test-Path -LiteralPath $helper)) {
            # One that shows itself late takes an ended turn's wait back.
            if ((Write-StrideUserWaitFile -Path $helper -Text '1') -and (Test-Path -LiteralPath $turn)) { $gone = $true }
        }
    } elseif ($helper -and $EventName -ceq 'SubagentStop') {
        Remove-Item -Force -LiteralPath $helper -ErrorAction SilentlyContinue
    } elseif ($EventName -ceq 'PostToolUse') {
        $left = Get-StrideUserWaitLeft -Text $InputText
        if ($left -ceq 'kept') { [void](Write-StrideUserWaitFile -Path (Join-Path $dir ($works + 'kept')) -Text '1') }
        elseif ($left) { [void](Write-StrideUserWaitFile -Path (Join-Path $dir ($works + $left + '-' + [guid]::NewGuid().ToString('N'))) -Text '1') }
    } elseif ($EventName -ceq 'Notification' -and @('shell', 'agent') -ccontains $in.Type) {
        # It names no shell and no agent, so one end takes away one of its kind.
        $one = @([IO.Directory]::GetFiles($dir, $works + $in.Type + '-*'))
        if ($one.Count -gt 0) { Remove-Item -Force -LiteralPath $one[0] -ErrorAction SilentlyContinue }
    } elseif ($EventName -ceq 'SessionEnd') {
        Remove-StrideUserWaitRecords -Dir $dir -Prefix $works
    }
    # The agent goes on. Copilot resumes it when work in the background is over,
    # and a new end of its turn starts the wait anew. A prompt of the user and the
    # end of the session clear every record below.
    if (($in.Agent -ceq 'main' -and $EventName -ceq 'PreToolUse') -or $EventName -ceq 'SubagentStop' -or
        ($EventName -ceq 'Notification' -and @('shell', 'agent') -ccontains $in.Type)) {
        if (Test-Path -LiteralPath $turn) {
            Remove-Item -Force -LiteralPath $turn -ErrorAction SilentlyContinue
            $gone = $true
        }
    }
    if ($EventName -ceq 'SessionEnd' -or ($EventName -ceq 'UserPromptSubmit' -and $in.Agent -ceq 'main')) {
        # A refused helper may end with no event at all, so the user's next
        # prompt clears every agent.
        if (@(Get-StrideUserWaitAgents -Dir $dir -Prefix $prefix).Count -gt 0) { $gone = $true }
        Remove-StrideUserWaitRecords -Dir $dir -Prefix $prefix
        $mine = ''
    } elseif (@('Notification', 'SubagentStart') -ccontains $EventName -or ($EventName -ceq 'SubagentStop' -and $in.Agent -ceq 'main')) {
        $mine = ''
    } elseif ($EventName -ceq 'PreToolUse') {
        # The agent's next tool call; ask_user's own opens a wait instead.
        if ($in.Tool -cne 'other') { return }
        if (Test-StrideUserWaitFresh -Path $mine) { $mine = '' }
    } elseif ($EventName -ceq 'PostToolUse' -or $EventName -ceq 'PostToolUseFailure') {
        # The answer to a question. Another tool's result ends nothing: a call
        # that needed no permission can finish beside an open prompt.
        if ($in.Tool -cne 'question') { return }
        if ((Read-StrideUserWaitFile -Path $mine) -cne 'question') { $mine = '' }
    }
    if ($mine -and (Test-Path -LiteralPath $mine)) {
        Remove-Item -Force -LiteralPath $mine -ErrorAction SilentlyContinue
        $gone = $true
    }
    if ($Mode -ceq 'stop' -and $in.Agent -ceq 'main' -and $in.Turn -and -not (Test-Path -LiteralPath (Join-Path $dir ('.user-wait-refused.' + $pair)))) {
        # One that counts already is the same wait: it keeps its start.
        if (-not (Test-StrideTurnWaitCounts -Dir $dir -Path $turn) -and (Write-StrideUserWaitFile -Path $turn -Text ([string]$at + ' ' + $gate))) {
            Start-StrideUserWaitSync -TaskId $c.TaskId -ClaimId $c.ClaimId -Delay ([string](Get-StrideTurnWaitSecs))
        }
    }
    # A record went away, or an earlier end got no answer.
    if ($gone -or ((Test-Path -LiteralPath $on) -and -not (Get-StrideUserWaitKind -Dir $dir -Prefix $prefix))) {
        Start-StrideUserWaitSync -TaskId $c.TaskId -ClaimId $c.ClaimId -Delay '0'
    }
}

# $input is read here, at the top level: reading it anywhere in this script
# leaves [Console]::OpenStandardInput() empty.
if ($Phase -eq 'user-wait' -or $Phase -eq 'user-wait-end' -or $Phase -eq 'user-wait-stop') {
    try {
        $uwText = @($input) -join "`n"
        $uwEvent = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
        $uwMode = if ($Phase -eq 'user-wait') { 'start' } elseif ($Phase -eq 'user-wait-stop') { 'stop' } else { 'end' }
        Invoke-StrideUserWait -Mode $uwMode -EventName $uwEvent -InputText $uwText | Out-Null
    } catch { }
    exit 0
}
if ($Phase -eq 'user-wait-sync') {
    $uwTask = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $uwClaim = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    $uwDelay = if ($args.Count -gt 3) { [string]$args[3] } else { '0' }
    try { Sync-StrideUserWait -TaskId $uwTask -ClaimId $uwClaim -Delay $uwDelay | Out-Null } catch { }
    exit 0
}
# (W3283) `stride-hook.ps1 step <explorer|planner|reviewer> <started|finished>`,
# the bash twin's copilot_step_report: the workflow skills run it, since this
# port registers no subagent dispatch hook. Any other argument does nothing.
if ($Phase -eq 'step') {
    $srName = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $srState = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    $srType = ''
    if ($srName -ceq 'explorer') { $srType = 'stride:task-explorer' }
    elseif ($srName -ceq 'planner') { $srType = 'Plan' }
    elseif ($srName -ceq 'reviewer') { $srType = 'stride:task-reviewer' }
    $srMode = ''
    if ($srState -ceq 'started') { $srMode = 'pre' }
    elseif ($srState -ceq 'finished') { $srMode = 'post' }
    if ($srType -and $srMode) {
        try { $null = Invoke-StrideAgentStep -Mode $srMode -InputText ('{"tool_input":{"subagent_type":"' + $srType + '"}}') } catch { }
    }
    exit 0
}
if ($Phase -eq 'session-signal-send') {
    $ssKey = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $ssAct = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    try { Send-StrideSessionSignal -Key $ssKey -Activity $ssAct } catch { }
    exit 0
}
if ($Phase -eq 'step-send') {
    $stTask = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $stClaim = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    $stStep = if ($args.Count -gt 3) { [string]$args[3] } else { '' }
    $stState = if ($args.Count -gt 4) { [string]$args[4] } else { '' }
    $stDur = if ($args.Count -gt 5) { [string]$args[5] } else { '' }
    try { Send-StrideStepChild -TaskId $stTask -ClaimId $stClaim -Step $stStep -State $stState -Dur $stDur } catch { }
    exit 0
}
if ($Phase -eq 'heartbeat-send') {
    $hbTask = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
    $hbClaim = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
    try { Send-StrideHeartbeat -TaskId $hbTask -ClaimId $hbClaim } catch { }
    exit 0
}

# (W3263, a port of stride W3261) Writes the SHA-256 hex of this session's id to .stride/.session-key,
# so the heartbeat path (which never reads stdin) can send the session signal.
# Only session_id is read from the hook input, which also carries the tool
# input; agent_id is never read, so a subagent keeps its parent's key. Only
# the hash is stored. Best-effort and silent. Defined here, above its one
# call, because a script's functions exist only once execution reaches them.
function Write-StrideSessionKey {
    param([string]$InputJson)
    # Only in a Stride project: a shell call elsewhere leaves no .stride/.
    if (-not (Test-Path -LiteralPath $StrideMd -PathType Leaf)) { return }
    $sid = ''
    try {
        $parsed = $InputJson | ConvertFrom-Json
        if ($parsed -and $parsed.PSObject.Properties.Name -contains 'session_id') { $sid = [string]$parsed.session_id }
    } catch { $sid = '' }
    if (-not $sid) { $sid = [string]$env:CLAUDE_SESSION_ID }
    if (-not (Test-StrideSessionIdOk -Id $sid)) { return }
    $key = Get-StrideSha256Hex -Text $sid
    $dir = Get-StrideDir
    $file = Join-Path $dir '.session-key'
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $old = ''
        try { $old = ([IO.File]::ReadAllText($file) -split "`n")[0] } catch { }
        if ($old -ceq $key) { return }
    }
    $tmp = $file + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText($tmp, "$key`n")
        Move-StrideStateFile -Tmp $tmp -Dest $file
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
}

# Exit early if no phase argument or no .stride.md
if (-not $Phase) { exit 0 }
if (-not (Test-Path $StrideMd)) { exit 0 }

# Read GitHub Copilot hook input from stdin
$Input = @($input) -join "`n"
if (-not $Input) { exit 0 }

# --- Extract the Bash command from hook JSON ---
$Command = ''
try {
    $json = $Input | ConvertFrom-Json
    $Command = $json.tool_input.command
} catch {
    # Fallback: simple string extraction for "command" : "value"
    if ($Input -match '"command"\s*:\s*"([^"]*)"') {
        $Command = $Matches[1]
    }
}

if (-not $Command) { exit 0 }
# (W3263) Before either phase's guard, so both pre and post refresh the key.
try { Write-StrideSessionKey -InputJson $Input } catch { }

# =========================================================================
# The stdout-preservation guard (W2182) — Windows half
# =========================================================================
#
# The bash half carries the full rationale; the short version is that this port
# resolves a Stride API response FILE-FIRST, so the question is not "does the
# body stay on stdout" but "does it reach EITHER tier the resolver reads". A
# target that is the canonical response file is one of the two delivery shapes
# this repository documents and is PERMITTED; anything that reaches neither tier
# is refused.
#
# THIS HALF EXISTS BECAUSE THE OTHER ONE CANNOT RUN HERE. stride-hook.sh execs
# this script on native Windows before it reads stdin, so a bash-only guard
# would leave every Windows session unguarded while looking complete.
#
# The five refusal messages are BYTE-IDENTICAL to the bash half's, and the
# suite asserts that. They are fixed ASCII strings selected by a switch: the
# command text carries a Bearer token and nothing derived from it may reach a
# message, a log or a file.
#
# EFFICACY IS UNVERIFIED ON THIS RUNTIME — see the bash half and
# github/copilot-cli#3874. Both channels are emitted for that reason.

$StrideGuardCanonMark = '__STRIDE_CANONICAL_RESPONSE__'
$StrideGuardMaxScan = 65536

function Set-StrideGuardCanonical {
    param([string]$Text)
    # Strip any pre-existing marker first, so a command cannot borrow its
    # meaning by containing it; only our own substitutions may create one.
    $t = $Text.Replace($StrideGuardCanonMark, '')
    # LONGEST FIRST: reversed, the bare relative spelling eats the tail of the
    # $CLAUDE_PROJECT_DIR form and leaves a fragment that blanks into a false
    # refusal of a documented call.
    $spellings = @(
        '${CLAUDE_PROJECT_DIR:-.}/.stride/.last-api-response.json',
        '${CLAUDE_PROJECT_DIR}/.stride/.last-api-response.json',
        '$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json',
        '${RESPONSE_FILE}',
        '$RESPONSE_FILE',
        './.stride/.last-api-response.json',
        '.stride/.last-api-response.json'
    )
    foreach ($s in $spellings) {
        $t = $t.Replace('"' + $s + '"', $StrideGuardCanonMark)
        $t = $t.Replace("'" + $s + "'", $StrideGuardCanonMark)
        $t = $t.Replace($s, $StrideGuardCanonMark)
    }
    return $t
}

function Join-StrideGuardContinuations {
    param([string]$Text)
    return ($Text -replace "\\\r?\n", ' ')
}

# Blank quoted spans to spaces, carrying quote state ACROSS NEWLINES and
# honouring the shell's escape asymmetry (\" does not close a double-quoted
# run; a backslash is literal inside single quotes). Length-preserving, so the
# raw and blanked views can be cut at shared offsets.
function Get-StrideGuardBlanked {
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    $q = ''
    $i = 0
    $n = $Text.Length
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($q -eq '') {
            if ($c -eq '\') {
                [void]$sb.Append(' ')
                if ($i + 1 -lt $n) { [void]$sb.Append(' '); $i += 2 } else { $i += 1 }
                continue
            }
            if ($c -eq '"' -or $c -eq "'") { $q = $c; [void]$sb.Append(' '); $i += 1; continue }
            [void]$sb.Append($c); $i += 1; continue
        }
        if ($q -eq '"' -and $c -eq '\') {
            [void]$sb.Append(' ')
            if ($i + 1 -lt $n) { [void]$sb.Append(' '); $i += 2 } else { $i += 1 }
            continue
        }
        if ($c -eq $q) { $q = ''; [void]$sb.Append(' '); $i += 1; continue }
        [void]$sb.Append(' '); $i += 1
    }
    return $sb.ToString()
}

# NOTE the wrapper skips. An ordinary `RESP=$(curl ... -o /tmp/x)` fuses the
# assignment and the command into one word, and `( curl ... > f )` or
# `if true; then curl ... -o f; fi` put `(` or `then` in command position -- each
# made the whole segment invisible to every rule. The caller neutralises the
# grouping characters; these keywords are skipped here. Kept in lockstep with the
# bash half, where the identical hole was found in review.
function Get-StrideGuardCmdWord {
    param([string]$Stage)
    foreach ($w in ($Stage -split '\s+')) {
        if ($w -eq '') { continue }
        if ($w -match '=') { continue }
        if ($w -in @('env','command','builtin','exec','nohup','time')) { continue }
        if ($w -in @('if','then','elif','else','fi','while','until','do','done','!')) { continue }
        return ($w -split '[\\/]')[-1]
    }
    return ''
}

function Get-StrideGuardEscapedGtBlanked {
    # A `>` the shell never reads as an operator, neutralised so no walk reads it
    # as one either. `--data-urlencode n=a\>` hands curl a LITERAL `>` and
    # redirects nothing; the scope walk used to blank the word after it (the URL,
    # when it stands there) and the redirect rule used to call it a redirect.
    #
    # ODD/EVEN is the distinction a `-replace` cannot make: `\>` is a literal
    # `>`, while `\\>` is an escaped BACKSLASH followed by a real operator. Only
    # an odd run of backslashes escapes the `>`, so the run has to be counted.
    #
    # Length-preserving, like every other pass over this view: the escaping
    # backslash and the `>` become two spaces, so the raw/blanked pairing offsets
    # still line up. Quote state is untouched -- a backslash is blanked only when
    # a `>` follows it, never when a quote does.
    param([string]$Text)
    $out = [System.Text.StringBuilder]::new($Text)
    $n = $Text.Length
    $i = 0
    while ($i -lt $n) {
        if ($Text[$i] -ne '\') { $i++; continue }
        $k = 0
        while ($i + $k -lt $n -and $Text[$i + $k] -eq '\') { $k++ }
        if (($k % 2) -eq 1 -and $i + $k -lt $n -and $Text[$i + $k] -eq '>') {
            $out[$i + $k - 1] = ' '
            $out[$i + $k]     = ' '
        }
        $i = $i + $k
    }
    return $out.ToString()
}

function Get-StrideGuardRedirectKind {
    param([string]$Segment)
    $n = $Segment.Length
    for ($i = 0; $i -lt $n; $i++) {
        if ($Segment[$i] -ne '>') { continue }
        # W2184 reordered this: the stderr-only exemption is tested BEFORE the
        # `>&2` rule, for the reason given on the bash half.
        $prev = if ($i -gt 0) { $Segment[$i - 1] } else { ' ' }
        if ($prev -eq '>') { continue }
        $merged = ($prev -eq '&')
        if (-not $merged -and $prev -eq '2') {
            $before = if ($i -gt 1) { $Segment[$i - 2] } else { ' ' }
            if ($before -eq ' ' -or $before -eq "`t" -or $i -eq 1) { continue }
        }
        if ($i + 2 -lt $n -and $Segment.Substring($i, 3) -eq '>&2') { return 'redirect' }
        $appending = ($i + 1 -lt $n -and $Segment[$i + 1] -eq '>')
        $opEnd = $i
        if ($appending -or ($i + 1 -lt $n -and $Segment[$i + 1] -eq '|')) { $opEnd = $i + 1 }
        $rest = if ($opEnd + 1 -lt $n) { $Segment.Substring($opEnd + 1) } else { '' }
        $rest = $rest.TrimStart(' ', "`t")
        $target = ($rest -split '[\s]', 2)[0]
        if ($target -eq $StrideGuardCanonMark) {
            if ($appending -or $merged) { return 'append' }
            continue
        }
        return 'redirect'
    }
    return ''
}

# (W2526, ported from stride W2522) The ONE exemption from the -o/--output
# refusal -- the twin of stride-hook.sh's _stride_guard_attachment_exempt, rule
# for rule; read that
# comment for why each rule exists. A GET of /api/tasks/<id>/attachments/<id>,
# one simple curl and nothing else (no operator, substitution, unquoted glob or
# $, double-quoted $ other than a plain $NAME or ${NAME}, or empty word),
# every option on the allowlist, exactly one -o/--output, whose target is an
# absolute literal path under this project's .stride/attachments/<dir>/<file>.
# Returns $true only for an exempt command.
function Test-StrideGuardAttachmentExempt {
    param([string]$Cmd)
    if ($Cmd.Length -gt 4000) { return $false }
    # Quote-aware tokeniser. Any operator, substitution, backtick, newline,
    # unquoted glob or brace character, or unterminated quote means a shape
    # this exemption never admits.
    $words = New-Object System.Collections.ArrayList
    $w = New-Object System.Text.StringBuilder
    $have = $false
    $q = ''
    $n = $Cmd.Length
    for ($i = 0; $i -lt $n; $i++) {
        $c = $Cmd[$i]
        if ($c -eq [char]"`n" -or $c -eq [char]"`r" -or $c -eq [char]'`') { return $false }
        if ($q -eq 's') {
            if ($c -eq [char]"'") { $q = '' } else { [void]$w.Append($c) }
            continue
        }
        if ($q -eq 'd') {
            if ($c -eq [char]'"') { $q = ''; continue }
            if ($c -eq [char]'\' -and ($i + 1) -lt $n) {
                $d = $Cmd[$i + 1]
                if ($d -eq [char]'"' -or $d -eq [char]'\' -or $d -eq [char]'$') { [void]$w.Append($d); $i++; continue }
            }
            # Inside double quotes only a plain $NAME or ${NAME} is one word
            # for certain; "$@", "${a[@]}", "$*" and the rest are refused.
            if ($c -eq [char]'$' -and -not ([regex]'\G(?:[A-Za-z_]|\{[A-Za-z_][A-Za-z0-9_]*\})').Match($Cmd, $i + 1).Success) { return $false }
            [void]$w.Append($c)
            continue
        }
        if ($c -eq [char]' ' -or $c -eq [char]"`t") {
            # An empty word ('' or "") is refused, as in the bash twin.
            if ($have -and $w.Length -eq 0) { return $false }
            if ($have) { [void]$words.Add($w.ToString()); [void]$w.Clear(); $have = $false }
            continue
        }
        $have = $true
        if ($c -eq [char]"'") { $q = 's'; continue }
        if ($c -eq [char]'"') { $q = 'd'; continue }
        if ($c -eq [char]'\') {
            if (($i + 1) -lt $n) { [void]$w.Append($Cmd[$i + 1]); $i++ }
            continue
        }
        # An unquoted $ is refused: the shell would split its expansion into
        # words this function never sees. A variable base must be quoted.
        if ('|&;<>()*?[]{}~$'.IndexOf($c) -ge 0) { return $false }
        [void]$w.Append($c)
    }
    if ($q -ne '') { return $false }
    if ($have -and $w.Length -eq 0) { return $false }
    if ($have) { [void]$words.Add($w.ToString()) }
    if ($words.Count -lt 1 -or $words[0] -cne 'curl') { return $false }

    $outs = 0; $api = 0; $pos = 0; $urlOk = $false; $target = ''; $expect = ''
    $urlRe = '\A(https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})/api/tasks/[0-9]{1,20}/attachments/[0-9]{1,20}\z'
    $flagLong = @('--silent', '--show-error', '--fail', '--fail-with-body', '--globoff',
        '--no-progress-meter', '--compressed', '--create-dirs')
    $valueLong = @('--header', '--user-agent', '--write-out', '--max-time', '--connect-timeout',
        '--retry', '--max-filesize', '--proto')
    for ($k = 1; $k -lt $words.Count; $k++) {
        $word = [string]$words[$k]
        if ($word -clike '*/api/*') { $api++ }
        if ($expect) {
            if ($expect -eq 'output') { $target = $word }
            elseif ($expect -eq 'method' -and $word -cne 'GET') { return $false }
            $expect = ''
            continue
        }
        $eq = $word.IndexOf('=')
        $longName = if ($eq -gt 0) { $word.Substring(0, $eq) } else { $word }
        if ($word -ceq '--output') { $outs++; $expect = 'output' }
        elseif ($word -clike '--output=*') { $outs++; $target = $word.Substring(9) }
        elseif ($word -ceq '--request') { $expect = 'method' }
        elseif ($word -clike '--request=*') { if ($word.Substring(10) -cne 'GET') { return $false } }
        elseif ($flagLong -ccontains $word) { }
        elseif ($valueLong -ccontains $word) { $expect = 'value' }
        elseif ($eq -gt 0 -and ($valueLong -ccontains $longName)) { }
        elseif ($word -ceq '-' -or $word -clike '--*') { return $false }
        elseif ($word.Length -ge 2 -and $word[0] -eq [char]'-') {
            $cluster = $word.Substring(1)
            for ($j = 0; $j -lt $cluster.Length; $j++) {
                $ch = $cluster[$j]
                $restOf = $cluster.Substring($j + 1)
                if ('sSfg'.IndexOf($ch) -ge 0) { continue }
                if ($ch -ceq [char]'o') {
                    $outs++
                    if ($restOf) { $target = $restOf } else { $expect = 'output' }
                    break
                }
                if ($ch -ceq [char]'X') {
                    if ($restOf) { if ($restOf -cne 'GET') { return $false } } else { $expect = 'method' }
                    break
                }
                # A value-taking short option consumes the rest of the cluster,
                # or the next word, so a value is never read as an option.
                if ('HAwm'.IndexOf($ch) -ge 0) {
                    if (-not $restOf) { $expect = 'value' }
                    break
                }
                return $false
            }
        }
        else {
            $pos++
            if ($word -cmatch $urlRe) { $urlOk = $true }
        }
    }
    if ($expect -or $outs -ne 1 -or $api -ne 1 -or $pos -ne 1 -or -not $urlOk) { return $false }

    try { $root = ([System.IO.Path]::GetFullPath($ProjectDir)).TrimEnd('\', '/') } catch { return $false }
    $t = $target.Replace('\', '/')
    $prefix = $root.Replace('\', '/') + '/.stride/attachments/'
    if (-not $t.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $false }
    $rest = $t.Substring($prefix.Length)
    $slash = $rest.IndexOf('/')
    if ($slash -lt 0) { return $false }
    $dir = $rest.Substring(0, $slash)
    $file = $rest.Substring($slash + 1)
    if ($dir -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { return $false }
    if ($file -cnotmatch '\A[A-Za-z0-9_-][A-Za-z0-9._-]{0,163}\z' -or $file -ceq 'manifest.json') { return $false }
    $strideDir = Join-Path $root '.stride'
    $adir = Join-Path $strideDir 'attachments'
    foreach ($p in @($strideDir, $adir, (Join-Path $adir $dir))) {
        if (Test-Path -LiteralPath $p) {
            $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            if ($null -eq $item -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
        }
    }
    return $true
}

function Get-StrideGuardReason {
    param([string]$Raw)
    if ($Raw -notmatch '/api/tasks/') { return '' }
    if ($Raw -notmatch 'curl') { return '' }
    # (W2526) The attachment re-fetch exemption: one simple curl GET of an
    # attachments path whose single -o lands under .stride/attachments/. The
    # bash twin returns it from its scope test; here the scope test is these
    # inline early returns, so the exemption is one more of them.
    if (Test-StrideGuardAttachmentExempt $Raw) { return '' }

    $marked  = Set-StrideGuardCanonical -Text $Raw
    $joined  = Join-StrideGuardContinuations -Text $marked
    $whole   = $false
    if ([System.Text.Encoding]::UTF8.GetByteCount($joined) -le $StrideGuardMaxScan) {
        $scan = Get-StrideGuardBlanked -Text $joined
    } else {
        # Above the ceiling: stateless, and judged as ONE unit. Segmenting
        # unblanked text shatters the command on the `;` inside its own payload
        # and drops a hiding flag into a fragment with no endpoint beside it.
        $scan = $joined
        $whole = $true
    }
    # Neutralise the shell's GROUPING characters in the operator view, each
    # replaced by a space so the substitution is LENGTH-PRESERVING and the
    # pairing offsets still line up. Quoted spans are already blanked, so a `(`
    # or `{` surviving here is genuinely shell syntax and never payload.
    $scan = ($scan -replace '[()`{}]', ' ')
    # And an escaped `>`, which needs a backslash-run count rather than a
    # -replace. One pass here serves both consumers: the scope test and the
    # redirect rule. The bash half cuts at the same place.
    $scan = Get-StrideGuardEscapedGtBlanked -Text $scan
    if ($scan.Length -ne $joined.Length) { $scan = $joined; $whole = $true }

    # Boundaries located in the BLANKED view so a separator inside a quoted
    # payload cannot split a command; both views cut at those same offsets.
    $pairs = @()
    if ($whole) {
        $pairs += ,@($joined, $scan)
    } else {
        $start = 0; $i = 0; $n = $scan.Length
        while ($i -lt $n) {
            $two = if ($i + 1 -lt $n) { $scan.Substring($i, 2) } else { '' }
            if ($two -eq '&&' -or $two -eq '||') {
                if ($i -gt $start) { $pairs += ,@($joined.Substring($start, $i - $start), $scan.Substring($start, $i - $start)) }
                $i += 2; $start = $i; continue
            }
            if ($scan[$i] -eq ';' -or $scan[$i] -eq "`n") {
                if ($i -gt $start) { $pairs += ,@($joined.Substring($start, $i - $start), $scan.Substring($start, $i - $start)) }
                $i += 1; $start = $i; continue
            }
            $i += 1
        }
        if ($n -gt $start) { $pairs += ,@($joined.Substring($start, $n - $start), $scan.Substring($start, $n - $start)) }
    }

    foreach ($pair in $pairs) {
        $segRaw = $pair[0]
        $seg    = $pair[1]
        # W2184: scope is judged on raw text with redirect TARGETS blanked, so
        # `curl https://example.test/x > /tmp/api/tasks/9/complete` is permitted --
        # there the endpoint appears only where the output was going. The bash
        # half got this fix first; the two halves must not disagree.
        #
        # In WHOLE mode $seg is the unblanked command, so a `>` in a live payload
        # reads as an operator and would blank the URL out of the scope view --
        # a false permit on the branch that exists to over-refuse. There the raw
        # text is the scope text. See the bash half for why all three ports cut
        # at the same place.
        if ($whole) {
            $scopeText = $segRaw
        } else {
            $scopeText = $segRaw
            $sn = $seg.Length
            $si = 0
            $sb = [System.Text.StringBuilder]::new($scopeText)
            while ($si -lt $sn) {
                if ($seg[$si] -ne '>') { $si++; continue }
                $sj = $si + 1
                while ($sj -lt $sn -and ($seg[$sj] -eq '>' -or $seg[$sj] -eq '|' -or $seg[$sj] -eq '&')) { $sj++ }
                while ($sj -lt $sn -and ($seg[$sj] -eq ' ' -or $seg[$sj] -eq "`t")) { $sj++ }
                while ($sj -lt $sn -and $seg[$sj] -notmatch '[\s;|&]') {
                    if ($sj -lt $sb.Length) { $sb[$sj] = ' ' }
                    $sj++
                }
                $si = $sj
            }
            $scopeText = $sb.ToString()
        }
        if ($scopeText -notmatch '/api/tasks/') { continue }

        $sawCurl = $false
        $first = $true
        $canonCaptured = $false
        foreach ($stage in ($seg -split '\|')) {
            $word = Get-StrideGuardCmdWord -Stage $stage
            $isCurl = ($word -eq 'curl') -or ($whole -and ($stage -match '(^|\s)curl(\s|$)'))
            if ($isCurl) {
                $sawCurl = $true
                $tokens = @($stage -split '\s+' | Where-Object { $_ -ne '' })
                for ($t = 0; $t -lt $tokens.Count; $t++) {
                    $tok = $tokens[$t]
                    # -ceq, NOT -eq. PowerShell's -eq is CASE-INSENSITIVE, so
                    # `-eq '-O'` also matches `-o` -- which made every `-o`
                    # report as `remote` and, worse, refused `-o <canonical>`
                    # that the bash half permits. curl's own grammar is
                    # case-sensitive here (-o and -O are different options), so
                    # every option comparison in this loop must be too.
                    if ($tok -ceq '-O' -or $tok -ceq '--remote-name') { return 'remote' }
                    # W2184: named before the generic --* skip, for the reason
                    # given on the bash half.
                    if ($tok -ceq '--remote-name-all') { return 'remote' }
                    if ($tok -ceq '-o' -or $tok -ceq '--output') {
                        $target = if ($t + 1 -lt $tokens.Count) { $tokens[$t + 1] } else { '' }
                        if ($target -ne $StrideGuardCanonMark) { return 'flag' }
                        $canonCaptured = $true
                        $t += 1
                        continue
                    }
                    if ($tok.StartsWith('--output=')) {
                        if ($tok.Substring(9) -ne $StrideGuardCanonMark) { return 'flag' }
                        $canonCaptured = $true
                        continue
                    }
                    if ($tok.StartsWith('--')) { continue }
                    if ($tok.StartsWith('-')) {
                        if ($tok -cmatch 'O') { return 'remote' }
                        $oi = $tok.IndexOf('o')
                        if ($oi -ge 1) {
                            $attached = $tok.Substring($oi + 1)
                            if ($attached -eq '') {
                                $target = if ($t + 1 -lt $tokens.Count) { $tokens[$t + 1] } else { '' }
                                if ($target -ne $StrideGuardCanonMark) { return 'flag' }
                                $t += 1
                            } elseif ($attached -ne $StrideGuardCanonMark) {
                                return 'flag'
                            }
                        }
                    }
                }
                $first = $false
                continue
            }
            # An ALLOWLIST, not the denylist this started as: the question is
            # whether the body reaches a channel the resolver reads, and
            # `| python3 -m json.tool` takes it away exactly as `| jq` does. A
            # tee whose target is the CANONICAL file fills Tier 1, after which
            # anything downstream is safe -- that shape combines two things the
            # skills endorse. Lockstep with the bash half.
            if (-not $first -and $sawCurl -and $word -ne '') {
                if ($word -eq 'tee') {
                    if ($stage -match [regex]::Escape($StrideGuardCanonMark)) {
                        # APPEND MODE IS NOT A CAPTURE: a second JSON document
                        # after the first makes Tier 1 unparsable, so the
                        # response is lost. Lockstep with the bash half.
                        $teeWords = @($stage -split '\s+' | Where-Object { $_ -ne '' })
                        if (($teeWords -ccontains '-a') -or ($teeWords -ccontains '--append')) {
                            return 'append'
                        }
                        $canonCaptured = $true
                    }
                } elseif (-not $canonCaptured) {
                    return 'pipe'
                }
            }
            $first = $false
        }
        if (-not $sawCurl) { continue }
        # Skipped once Tier 1 is filled: `curl ... | tee <canonical> >/dev/null`
        # has already delivered the body. Lockstep with the bash half.
        if ($canonCaptured) { continue }
        $kind = Get-StrideGuardRedirectKind -Segment $seg
        if ($kind -ne '') { return $kind }
    }
    return ''
}

function Deny-StrideGuard {
    param([string]$Kind)
    # BYTE-IDENTICAL to the bash half. Fixed strings, selected by kind; the
    # command is never interpolated.
    switch ($Kind) {
        'flag'     { $msg = 'Refused by the Copilot preToolUse deny contract: this writes the Stride response to a file the plugin does not read. This port resolves a response FILE-FIRST -- .stride/.last-api-response.json is Tier 1 and the tool stdout is Tier 2 -- so the body has to reach one of those two, and a different -o/--output target reaches neither. Nothing then records the loop state, the Stop gate cannot see that the task was completed, changed_files lands empty and after_goal detection falls back to a fresh API call, none of it with an error. Either let the body print, pipe it through tee, or point --output at the canonical file this port documents.' }
        'remote'   { $msg = 'Refused by the Copilot preToolUse deny contract: -O/--remote-name names the output file after the URL, so it can never be the canonical response file this port reads. This port resolves a response FILE-FIRST -- .stride/.last-api-response.json is Tier 1 and the tool stdout is Tier 2 -- and a server-named file is neither. Nothing then records the loop state, the Stop gate cannot see that the task was completed, and after_goal detection falls back to a fresh API call, silently. Let the body print, pipe it through tee, or point --output at the canonical file.' }
        'pipe'     { $msg = 'Refused by the Copilot preToolUse deny contract: piping the Stride response into another command consumes it before the plugin reads it. This port resolves a response FILE-FIRST -- .stride/.last-api-response.json is Tier 1 and the tool stdout is Tier 2 -- and a consumer leaves a truncated or reshaped body in the one channel that was going to carry it, so the loop state is never recorded and the Stop gate cannot see the completion. tee is the ONLY pipe permitted here, because it passes stdout through unchanged; every other command is refused rather than matched against a list of known ones. To read a field, capture first -- tee into the canonical response file, which is also what lets a query follow -- and query the file afterwards.' }
        'redirect' { $msg = 'Refused by the Copilot preToolUse deny contract: this redirect takes the Stride response off stdout to somewhere the plugin does not read. This port resolves a response FILE-FIRST -- .stride/.last-api-response.json is Tier 1 and the tool stdout is Tier 2 -- so redirecting elsewhere loses the body from both, the loop state is never recorded and the Stop gate cannot see that the task was completed. A stderr-only redirect (2>, 2>>, 2>&1) is fine and is not refused, because it leaves the body where the plugin reads it. Pipe through tee, or redirect to the canonical response file this port documents.' }
        'append'   { $msg = 'Refused by the Copilot preToolUse deny contract: appending to the canonical response file, or merging stderr into it, corrupts the one document the plugin parses. This port reads .stride/.last-api-response.json as a single JSON value, so a second response concatenated after the first -- or a curl progress line merged in -- makes it unparsable, the file-first resolver falls through, and the response is lost exactly as if it had never been captured. Truncate rather than append: use a single > to the canonical file, or pipe through tee.' }
        default    { return }
    }
    $doc = [pscustomobject]@{
        permissionDecision       = 'deny'
        permissionDecisionReason = $msg
    } | ConvertTo-Json -Compress
    [Console]::Out.Write($doc + "`n")
    [Console]::Error.Write($msg + "`n")
    exit 2
}

if ($Phase -eq 'pre') {
    $StrideGuardHit = Get-StrideGuardReason -Raw $Command
    if ($StrideGuardHit -ne '') { Deny-StrideGuard -Kind $StrideGuardHit }
}

# --- Determine which Stride hook to run ---
# Routing:
#   post + /api/tasks/claim        → before_doing
#   pre  + /api/tasks/:id/complete → after_doing  (blocks completion if it fails)
#   post + /api/tasks/:id/complete → before_review
#   post + /api/tasks/:id/mark_reviewed → after_review

$HookName = ''

# (D515) Whether a command only READS text that names the claim endpoint. The
# twin of copilot_claim_only_read, whose comment holds the reasons.
function Test-ClaimOnlyRead {
    param([string]$Text)
    if ($Text.Length -gt 4096 -or $Text -match '[({`]|\\>') { return $false }
    $readers = @('cd', 'echo', 'grep', 'egrep', 'fgrep', 'rg', 'ag', 'git', 'cat', 'sed', 'head', 'tail', 'less', 'wc', 'sort', 'ls', 'Get-Content', 'Select-String')
    foreach ($part in ($Text.Replace('>&', ' ').Replace('&>', ' ') -split '[;|&\n]')) {
        $word = ($part.Trim() -split '\s+')[0]
        if ($word -and $readers -cnotcontains $word) { return $false }
    }
    return $true
}

switch ($Phase) {
    'post' {
        if ($Command -match '/api/tasks/claim') {
            if (-not (Test-ClaimOnlyRead -Text $Command)) { $HookName = 'before_doing' }
        } elseif ($Command -match '/api/tasks/[^/]+/mark_reviewed') {
            $HookName = 'after_review'
        } elseif ($Command -match '/api/tasks/[^/]+/complete') {
            $HookName = 'before_review'
        }
    }
    'pre' {
        if ($Command -match '/api/tasks/[^/]+/complete') {
            $HookName = 'after_doing'
        }
    }
}

# Not a Stride API call — exit cleanly
if (-not $HookName) { exit 0 }

# Compute the claim-time dirty baseline (W1516). Mirror of
# stride-hook.sh:_compute_dirty_baseline: returns base64 of newline-joined
# "<blobsha>`t<path>" lines for every path git currently reports dirty
# (modified/staged/untracked-not-ignored), where the sha is git's content hash
# of the CURRENT file. Only hashes + paths — never file contents. Quoted
# (special-char) paths are skipped (they fall through to being captured). Empty
# string on any failure (git absent, not a repo, clean tree).
function Get-DirtyBaseline {
    param([string]$Dir)
    try {
        $status = & git -C $Dir status --porcelain 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $status) { return '' }
        $lines = @()
        foreach ($entry in @($status)) {
            if ($entry.Length -lt 4) { continue }
            $p = $entry.Substring(3)
            if ($p -match ' -> ') { $p = ($p -split ' -> ')[-1] }
            if ($p.StartsWith('"')) { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $Dir $p) -PathType Leaf)) { continue }
            $sha = & git -C $Dir hash-object $p 2>$null
            if ($LASTEXITCODE -eq 0 -and $sha) { $lines += "$(($sha | Out-String).Trim())`t$p" }
        }
        if ($lines.Count -eq 0) { return '' }
        return [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))
    } catch {
        return ''
    }
}

# Decode $env:TASK_DIRTY_BASELINE (base64 of "<sha>`t<path>" lines) into a
# path -> sha hashtable (W1516). Empty hashtable when unset or undecodable.
function Get-ClaimDirtyBaselineMap {
    $map = @{}
    $blB64 = [System.Environment]::GetEnvironmentVariable('TASK_DIRTY_BASELINE', 'Process')
    if (-not $blB64) { return $map }
    try {
        $txt = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($blB64))
        foreach ($line in ($txt -split "`n")) {
            $ti = $line.IndexOf("`t")
            if ($ti -gt 0) { $map[$line.Substring($ti + 1)] = $line.Substring(0, $ti) }
        }
    } catch {
        $map = @{}
    }
    return $map
}

# (D118) Read the canonical API-response snapshot. Returns the parsed object
# when the file exists and holds valid JSON, else $null so callers fall back to
# the tool_response parse. Defined ahead of the claim env-cache block and
# Get-ResponsePayload so both can prefer the file. Best-effort fast path — the
# reliability guarantee is D119's hook-initiated fresh call.
function Read-CanonicalResponse {
    if (-not $ResponseFile) { return $null }
    if (-not (Test-Path -LiteralPath $ResponseFile -PathType Leaf)) { return $null }
    $content = $null
    try { $content = Get-Content -LiteralPath $ResponseFile -Raw -ErrorAction Stop } catch { return $null }
    if (-not $content) { return $null }
    try { return ($content | ConvertFrom-Json) } catch { return $null }
}

# (W1609) Capture THIS call's API response to the canonical file so the file-
# first resolver and the claim env-cache refresh read the CURRENT call's data
# rather than a stale prior-call file. Only complete, valid JSON is written — a
# truncated stdout leaves any out-of-band copy intact so a value written by a
# curl passthrough (or a later phase) survives. Best-effort; never throws.
function Save-CanonicalResponse {
    param([string]$InputJson)
    if (-not $ResponseFile) { return }
    if (-not $InputJson) { return }
    $parsed = $null
    try { $parsed = $InputJson | ConvertFrom-Json } catch { return }
    if ($null -eq $parsed) { return }
    # Piped, not .Properties.Name, which throws on an empty object in strict mode
    # and ended the hook before its section (D515).
    if (@($parsed.PSObject.Properties | ForEach-Object { $_.Name }) -notcontains 'tool_response') { return }
    $resp = $parsed.tool_response
    if (-not $resp) { return }

    $payloadStr = $null
    if ($resp -is [PSCustomObject] -and @($resp.PSObject.Properties | ForEach-Object { $_.Name }) -contains 'stdout') {
        $payloadStr = [string]$resp.stdout
    } elseif ($resp -is [string]) {
        $payloadStr = $resp
    } elseif ($resp -is [PSCustomObject]) {
        try { $payloadStr = ($resp | ConvertTo-Json -Depth 100 -Compress) } catch { return }
    }
    if (-not $payloadStr) { return }
    # A truncated blob must never overwrite a good file — only persist valid JSON.
    try { $null = $payloadStr | ConvertFrom-Json } catch { return }

    # Best-effort — an unwritten file just falls back to the stdout parse.
    $null = Write-StrideStateFile -Dest $ResponseFile -Text $payloadStr
}

# THIS call's payload only — the mirror of the bash twin's Tier 1, and
# deliberately NOT Get-ResponsePayload, which is canonical-file-first (D118).
# .stride/.last-api-response.json survives across calls, so on a truncated 422
# that helper resolves the previous CLAIM payload — which carries both fields —
# and would record a completion that never happened.
#
# The RAW body of this call, before any parse — so the unparsable diagnostic can
# distinguish "no body at all" from "a body that failed to parse".
# Get-OwnCallPayload returns $null for four different reasons and only one of
# them is a parse failure, so it cannot be used to decide that question.
# Render a `tool_response.stdout` value as the TEXT the bash twin would see,
# which is what `jq -r '.stdout // ""'` produces:
#   - jq's `//` treats null and false as absent, yielding the empty string;
#   - `jq -r` prints a string RAW, without quotes;
#   - every other type is re-serialised as compact JSON.
# Without this, an object-shaped stdout diverges hard: `[string]$obj` renders
# the PowerShell hashtable form "@{a=1}", which is not JSON, so this half would
# announce an unparsable body and record nothing while the bash twin parsed the
# re-serialised object and recorded a completion. Today's Copilot harness always
# supplies stdout as a string, so neither path is reachable — but the task's
# pitfall is that the halves must not diverge on JSON type handling AT THE PARSE
# BOUNDARY, and this is that boundary.
function ConvertTo-OwnCallText {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return '' } }
    if ($Value -is [string]) { return $Value }
    # -Depth 100 is ConvertTo-Json's maximum, so truncation needs a value nested
    # deeper than any real API response; -WarningAction SilentlyContinue is what
    # makes the branch SAFE rather than merely unlikely. Past the depth limit
    # PowerShell emits "Resulting JSON is truncated..." on the WARNING stream,
    # which pwsh writes to STDOUT — corrupting the single JSON document this
    # script is contracted to emit, and diverging from the bash twin, whose `jq`
    # has no depth limit and writes nothing. Only the four fields at depth 2 are
    # ever read from the result, so even a truncated serialisation still yields
    # the correct record.
    try { return ($Value | ConvertTo-Json -Compress -Depth 100 -WarningAction SilentlyContinue) } catch { return '' }
}

function Get-OwnCallRawBody {
    param([string]$InputJson)
    if (-not $InputJson) { return '' }
    try { $parsed = $InputJson | ConvertFrom-Json } catch { return '' }
    if ($null -eq $parsed) { return '' }
    if ($parsed.PSObject.Properties.Name -notcontains 'tool_response') { return '' }
    $resp = $parsed.tool_response
    if (-not $resp) { return '' }
    if ($resp -is [PSCustomObject] -and $resp.PSObject.Properties.Name -contains 'stdout') {
        return (ConvertTo-OwnCallText -Value $resp.stdout)
    } elseif ($resp -is [string]) {
        return $resp
    }
    return ''
}

# The elseif-never-fall-through rule matters here: a TRUNCATED stdout must
# resolve to $null, never to the wrapper object, or the wrapper would be handed
# to Test-LoopStatePayloadOk as though it were the payload.
function Get-OwnCallPayload {
    param([string]$InputJson)
    if (-not $InputJson) { return $null }
    try { $parsed = $InputJson | ConvertFrom-Json } catch { return $null }
    if ($null -eq $parsed) { return $null }
    if ($parsed.PSObject.Properties.Name -notcontains 'tool_response') { return $null }
    $resp = $parsed.tool_response
    if (-not $resp) { return $null }
    if ($resp -is [PSCustomObject] -and $resp.PSObject.Properties.Name -contains 'stdout') {
        # Via ConvertTo-OwnCallText, so a non-string stdout resolves the same
        # way the bash twin's `jq -r` resolves it rather than through
        # [string]'s "@{...}" rendering.
        $text = ConvertTo-OwnCallText -Value $resp.stdout
        if (-not $text) { return $null }
        try { return ($text | ConvertFrom-Json) } catch { return $null }
    } elseif ($resp -is [string]) {
        try { return ($resp | ConvertFrom-Json) } catch { return $null }
    } elseif ($resp -is [PSCustomObject]) {
        return $resp
    }
    return $null
}

# --- (W2537) The claimed task, kept in .stride/.task-<stem>.json -------------
# The twin of the bash half's task_file_stem / claim_identity_proven /
# write_task_file; the bash comments carry the reasoning. These sit above the
# claim block below because PowerShell resolves a function only once its
# definition has run -- which is also why ConvertTo-OwnCallText,
# Get-OwnCallRawBody and Get-OwnCallPayload now live just above this point.
#
# What is written is the RAW text of the response's top-level `data` member,
# with the whitespace between tokens dropped -- never a ConvertTo-Json
# re-serialisation, which rewrites ISO timestamps as DateTime values and
# re-spells some escapes. For the compact JSON the API sends, that text is
# byte-identical to the bash half's `jq -c '.data'`; where the two could differ
# (jq lower-cases a \u escape), they are still equal as JSON.
function Get-TopLevelMemberJson {
    param([string]$Text, [string]$Name)
    if (-not $Text) { return $null }
    $sb = New-Object System.Text.StringBuilder
    $depth = 0; $inStr = $false; $esc = $false
    $wantKey = $false; $strIsKey = $false; $strStart = -1; $pendingKey = $null
    $capturing = $false; $capDepth = 0
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($capturing) {
            if ($inStr) {
                [void]$sb.Append($c)
                if ($esc) { $esc = $false }
                elseif ($c -eq [char]'\') { $esc = $true }
                elseif ($c -eq [char]'"') { $inStr = $false }
                continue
            }
            if ([char]::IsWhiteSpace($c)) { continue }
            # Only an object member is a task; anything else is refused.
            if ($capDepth -eq 0 -and $c -ne [char]'{') { return $null }
            [void]$sb.Append($c)
            if ($c -eq [char]'"') { $inStr = $true }
            elseif ($c -eq [char]'{' -or $c -eq [char]'[') { $capDepth++ }
            elseif ($c -eq [char]'}' -or $c -eq [char]']') {
                $capDepth--
                if ($capDepth -eq 0) { return $sb.ToString() }
            }
            continue
        }
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq [char]'\') { $esc = $true }
            elseif ($c -eq [char]'"') {
                $inStr = $false
                if ($strIsKey) { $pendingKey = $Text.Substring($strStart, $i - $strStart); $wantKey = $false }
            }
            continue
        }
        if ($c -eq [char]'"') {
            $inStr = $true; $strIsKey = ($depth -eq 1 -and $wantKey); $strStart = $i + 1
        } elseif ($c -eq [char]'{' -or $c -eq [char]'[') {
            $depth++
            if ($depth -eq 1) { $wantKey = ($c -eq [char]'{') }
        } elseif ($c -eq [char]'}' -or $c -eq [char]']') {
            $depth--
        } elseif ($c -eq [char]',' -and $depth -eq 1) {
            $wantKey = $true
        } elseif ($c -eq [char]':' -and $depth -eq 1) {
            if ($pendingKey -ceq $Name) { $capturing = $true }
            $pendingKey = $null
        }
    }
    return $null
}

# The file-name stem: the identifier when the whole string is 1-64 characters
# of [A-Za-z0-9_-], else a non-negative integer id, else ''.
function Get-TaskFileStem {
    param($Task)
    if ($null -eq $Task -or -not ($Task -is [PSCustomObject])) { return '' }
    $props = $Task.PSObject.Properties.Name
    if (($props -contains 'identifier') -and ($Task.identifier -is [string]) -and
        ($Task.identifier -cmatch '\A[A-Za-z0-9_-]{1,64}\z')) {
        return $Task.identifier
    }
    if ($props -contains 'id') {
        $id = $Task.id
        if (($id -is [int] -or $id -is [long]) -and $id -ge 0) { return [string]$id }
        if (($id -is [string]) -and ($id -cmatch '\A[0-9]{1,20}\z')) { return $id }
    }
    return ''
}

# The text of the file a "Full output saved to: <path>" notice names, or $null.
# The same parse as the claim block's Shape 4: the path is harness-controlled,
# so it must be an existing regular file, and it is only ever read and parsed.
# ReadAllText rather than Get-Content, whose Windows PowerShell 5.1 default is
# the ANSI code page and would mangle non-ASCII task text.
function Get-PersistedOutputText {
    param([string]$Notice)
    if (-not $Notice -or -not ($Notice -imatch 'saved to')) { return $null }
    $line = ($Notice -split "`n" | Where-Object { $_ -imatch 'saved to' } | Select-Object -First 1)
    if (-not $line) { return $null }
    $path = '/' + ($line -replace '^[^/]*/', '')
    $path = ($path.TrimEnd()) -replace '"$', ''
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try { return [System.IO.File]::ReadAllText($path) } catch { return $null }
}

# THIS call's own claim response, as @{ Obj; Text; Persisted } or $null. Text is
# the raw response text when there is any (an object-shaped tool_response has
# none); Persisted marks a response recovered through a saved-output notice.
function Get-ClaimOwnCall {
    param([string]$InputJson)
    $text = Get-OwnCallRawBody -InputJson $InputJson
    if ($text) {
        $obj = $null
        try { $obj = $text | ConvertFrom-Json } catch { $obj = $null }
        if ($obj -is [PSCustomObject]) { return @{ Obj = $obj; Text = $text; Persisted = $false } }
        $ptext = Get-PersistedOutputText -Notice $text
        if ($ptext) {
            $pobj = $null
            try { $pobj = $ptext | ConvertFrom-Json } catch { $pobj = $null }
            if ($pobj -is [PSCustomObject]) { return @{ Obj = $pobj; Text = $ptext; Persisted = $true } }
        }
        return $null
    }
    $obj = Get-OwnCallPayload -InputJson $InputJson
    if ($obj -is [PSCustomObject]) { return @{ Obj = $obj; Text = $null; Persisted = $false } }
    return $null
}

# The task object inside a response: `data` when it carries an id, else the
# response itself when it does -- the same choice the claim block makes.
function Get-ClaimTaskObject {
    param($Obj)
    if (-not ($Obj -is [PSCustomObject])) { return $null }
    $props = $Obj.PSObject.Properties.Name
    if (($props -contains 'data') -and ($Obj.data -is [PSCustomObject]) -and
        ($Obj.data.PSObject.Properties.Name -contains 'id') -and $Obj.data.id) {
        return $Obj.data
    }
    if (($props -contains 'id') -and $Obj.id) { return $Obj }
    return $null
}

# One naming tier: $null when the key never occurs, else $true only when every
# occurrence carries a cleanly read value equal to $Rid.
function Get-ClaimIdentityTier {
    param([string]$Text, [string]$KeyPattern, [string]$ValuePattern, $Rid)
    $k = [regex]::Matches($Text, $KeyPattern).Count
    if ($k -eq 0) { return $null }
    $vals = @([regex]::Matches($Text, $ValuePattern) | ForEach-Object {
        $m = $_
        $v = $null
        for ($g = 1; $g -lt $m.Groups.Count; $g++) {
            if ($m.Groups[$g].Success) { $v = $m.Groups[$g].Value; break }
        }
        $v
    })
    if ($vals.Count -ne $k) { return $false }
    if (-not ($Rid -is [string])) { return $false }
    foreach ($v in $vals) { if (-not ($v -is [string]) -or -not ($v -ceq $Rid)) { return $false } }
    return $true
}

# The twin of claim_identity_proven: every identifier the claim command names
# must be the one that came back; naming none passes unless $Require is set.
function Test-ClaimIdentityProven {
    param($Task, [string]$CommandText, [bool]$Require)
    $rid = $null
    if (($Task -is [PSCustomObject]) -and ($Task.PSObject.Properties.Name -contains 'identifier')) { $rid = $Task.identifier }
    $text = if ($CommandText) { $CommandText } else { '' }
    $bt = [char]0x60
    $arg = Get-ClaimIdentityTier -Text $text -Rid $rid `
        -KeyPattern '--arg[ \t]+identifier[ \t]' `
        -ValuePattern ("--arg[ \t]+identifier[ \t]+(?:'([^']*)'|""([^""\\`$$bt]*)""|([A-Za-z0-9_-]+)(?=[ \t\r\n;|&)]|\z))")
    $plain = Get-ClaimIdentityTier -Text $text -Rid $rid `
        -KeyPattern '"identifier"[ \t\r\n]*:(?![ \t\r\n]*\$)' `
        -ValuePattern '"identifier"[ \t\r\n]*:[ \t\r\n]*"([^"\\]*)"'
    $escTier = $null
    if ($null -eq $plain) {
        $escTier = Get-ClaimIdentityTier -Text $text -Rid $rid `
            -KeyPattern '\\"identifier\\"[ \t\r\n]*:(?![ \t\r\n]*\$)' `
            -ValuePattern '\\"identifier\\"[ \t\r\n]*:[ \t\r\n]*\\"([^"\\]*)\\"'
    }
    $said = @(@($arg, $plain, $escTier) | Where-Object { $null -ne $_ })
    if ($said.Count -eq 0) { return (-not $Require) }
    foreach ($s in $said) { if (-not $s) { return $false } }
    return $true
}

# Write the task text to .stride/.task-<stem>.json on Write-LoopState's
# mechanics. UTF-8 with no byte-order mark, one trailing LF, through a temp in
# .stride/ and a rename. Never fatal, and nothing reaches the output stream.
function Write-TaskFile {
    param($Task, [string]$Text)
    $stem = Get-TaskFileStem $Task
    if (-not $stem) {
        [Console]::Error.WriteLine('stride-hook: the claimed task carries neither a safe identifier nor a numeric id; no task file written')
        return
    }
    if (-not $Text) {
        [Console]::Error.WriteLine('stride-hook: the claimed task text could not be isolated; no task file written')
        return
    }
    $dir = Get-StrideDir
    $dest = Join-Path $dir (".task-{0}.json" -f $stem)
    if ((Test-Path -LiteralPath $dest) -and -not (Test-Path -LiteralPath $dest -PathType Leaf)) {
        [Console]::Error.WriteLine('stride-hook: the task-file path exists and is not a regular file; no task file written')
        return
    }
    $_tmp = $null
    try {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        }
        $_tmp = Join-Path $dir ("task-file.{0}.tmp" -f ([System.IO.Path]::GetRandomFileName()))
        [System.IO.File]::WriteAllText($_tmp, $Text + "`n", (New-Object System.Text.UTF8Encoding $false))
        Move-StrideStateFile -Tmp $_tmp -Dest $dest
    } catch {
        [Console]::Error.WriteLine('stride-hook: the task file could not be written or renamed into place; no task file written')
        if ($_tmp -and (Test-Path -LiteralPath $_tmp)) {
            Remove-Item -LiteralPath $_tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================================
# (W2526, ported from stride W2522) Task attachments -- the twin of
# stride-hook.sh's download_task_attachments. The contract is docs/porting-attachments.md; every
# name, cap, reason code and manifest field below comes from it, and the two
# halves write byte-identical manifest.json files for the same claim.
#
# Field values come from the RAW claim text through ConvertFrom-StrideJsonText,
# never ConvertFrom-Json: pwsh 7 turns an ISO 8601 string such as uploaded_at
# into a DateTime, and neither host round-trips a number literal, so a
# re-serialised value would not match what jq writes. Numbers keep their
# literal text; objects keep their key order (a duplicate key keeps its first
# position and its last value, as jq does).
#
# Windows PowerShell 5.1 is the shipping host: no ternary, no ??, no
# -SkipHttpErrorCheck. Requests go through System.Net.HttpWebRequest, which
# behaves the same on 5.1 and 7 for what this needs: AllowAutoRedirect off (a
# 3xx is recorded as http_<code>, so the token never follows a redirect), an
# explicit curl-like UserAgent, and a counted body copy that stops past
# byte_size.
# ============================================================================
$script:AttachmentFileBytes = 26214400
$script:AttachmentMaxFiles = 20
$script:AttachmentTotalBytes = 104857600
$script:AttachmentBudgetSeconds = 120

# Minimal JSON reader. Returns OrderedDictionary for objects, object[] for
# arrays, [string], $true/$false/$null, and a number as a PSCustomObject whose
# one property, StrideJsonNumber, holds the literal text. Throws on malformed
# input; the caller treats a throw as "no attachment list".
$script:StrideJsonNumberRe = New-Object System.Text.RegularExpressions.Regex('\G-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?')
$script:StrideJsonStopChars = [char[]]@([char]'"', [char]'\')

function ConvertFrom-StrideJsonText {
    param([string]$Text)
    $state = @{ s = $Text; i = 0 }
    $value = Read-StrideJsonValue $state
    Skip-StrideJsonSpace $state
    if ($state.i -ne $state.s.Length) { throw 'trailing data' }
    return , $value
}

function Skip-StrideJsonSpace {
    param($State)
    while ($State.i -lt $State.s.Length) {
        $c = $State.s[$State.i]
        if ($c -eq [char]' ' -or $c -eq [char]"`t" -or $c -eq [char]"`n" -or $c -eq [char]"`r") { $State.i++ } else { break }
    }
}

function Read-StrideJsonValue {
    param($State)
    Skip-StrideJsonSpace $State
    if ($State.i -ge $State.s.Length) { throw 'unexpected end' }
    $c = $State.s[$State.i]
    if ($c -eq [char]'{') {
        $State.i++
        $obj = New-Object System.Collections.Specialized.OrderedDictionary
        Skip-StrideJsonSpace $State
        if ($State.i -lt $State.s.Length -and $State.s[$State.i] -eq [char]'}') { $State.i++; return , $obj }
        while ($true) {
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length -or $State.s[$State.i] -ne [char]'"') { throw 'expected key' }
            $key = Read-StrideJsonString $State
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length -or $State.s[$State.i] -ne [char]':') { throw 'expected colon' }
            $State.i++
            $val = Read-StrideJsonValue $State
            $obj[$key] = $val
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length) { throw 'unexpected end' }
            if ($State.s[$State.i] -eq [char]',') { $State.i++; continue }
            if ($State.s[$State.i] -eq [char]'}') { $State.i++; return , $obj }
            throw 'expected , or }'
        }
    }
    if ($c -eq [char]'[') {
        $State.i++
        $list = New-Object System.Collections.ArrayList
        Skip-StrideJsonSpace $State
        if ($State.i -lt $State.s.Length -and $State.s[$State.i] -eq [char]']') { $State.i++; return , ($list.ToArray()) }
        while ($true) {
            $val = Read-StrideJsonValue $State
            [void]$list.Add($val)
            Skip-StrideJsonSpace $State
            if ($State.i -ge $State.s.Length) { throw 'unexpected end' }
            if ($State.s[$State.i] -eq [char]',') { $State.i++; continue }
            if ($State.s[$State.i] -eq [char]']') { $State.i++; return , ($list.ToArray()) }
            throw 'expected , or ]'
        }
    }
    if ($c -eq [char]'"') { return (Read-StrideJsonString $State) }
    # Compare in place rather than taking a Substring of the rest of the text,
    # which would make every scalar cost the length of the document.
    if ([string]::CompareOrdinal($State.s, $State.i, 'true', 0, 4) -eq 0) { $State.i += 4; return $true }
    if ([string]::CompareOrdinal($State.s, $State.i, 'false', 0, 5) -eq 0) { $State.i += 5; return $false }
    if ([string]::CompareOrdinal($State.s, $State.i, 'null', 0, 4) -eq 0) { $State.i += 4; return $null }
    $m = $script:StrideJsonNumberRe.Match($State.s, $State.i)
    if (-not $m.Success -or $m.Length -eq 0) { throw 'unexpected character' }
    $State.i += $m.Length
    return [pscustomobject]@{ StrideJsonNumber = $m.Value }
}

function Read-StrideJsonString {
    param($State)
    $State.i++
    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        if ($State.i -ge $State.s.Length) { throw 'unterminated string' }
        # Copy the run up to the next quote or backslash in one call.
        $stop = $State.s.IndexOfAny($script:StrideJsonStopChars, $State.i)
        if ($stop -lt 0) { throw 'unterminated string' }
        if ($stop -gt $State.i) {
            [void]$sb.Append($State.s, $State.i, $stop - $State.i)
            $State.i = $stop
        }
        $c = $State.s[$State.i]
        if ($c -eq [char]'"') { $State.i++; return $sb.ToString() }
        if ($c -eq [char]'\') {
            if ($State.i + 1 -ge $State.s.Length) { throw 'bad escape' }
            $e = $State.s[$State.i + 1]
            $State.i += 2
            switch -CaseSensitive ([string]$e) {
                '"' { [void]$sb.Append('"') }
                '\' { [void]$sb.Append('\') }
                '/' { [void]$sb.Append('/') }
                'b' { [void]$sb.Append([char]8) }
                'f' { [void]$sb.Append([char]12) }
                'n' { [void]$sb.Append([char]10) }
                'r' { [void]$sb.Append([char]13) }
                't' { [void]$sb.Append([char]9) }
                'u' {
                    if ($State.i + 4 -gt $State.s.Length) { throw 'bad unicode escape' }
                    $hex = $State.s.Substring($State.i, 4)
                    if ($hex -notmatch '\A[0-9A-Fa-f]{4}\z') { throw 'bad unicode escape' }
                    [void]$sb.Append([char][Convert]::ToInt32($hex, 16))
                    $State.i += 4
                }
                default { throw 'bad escape' }
            }
            continue
        }
    }
}

function Test-StrideJsonNumber {
    param($Value)
    return ($null -ne $Value -and $Value -is [System.Management.Automation.PSCustomObject] -and
        ($Value.PSObject.Properties.Name -contains 'StrideJsonNumber'))
}

# A JSON number's value as [decimal] when it is integral, else $null. jq's
# `. == floor` test, applied to the literal.
function Get-StrideJsonInteger {
    param($Value)
    if (-not (Test-StrideJsonNumber $Value)) { return $null }
    $d = [decimal]0
    $styles = [System.Globalization.NumberStyles]::Float
    if (-not [decimal]::TryParse($Value.StrideJsonNumber, $styles, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $null }
    if ($d -ne [decimal]::Floor($d)) { return $null }
    return $d
}

# jq -c's string escaping, exactly: \" \\ \b \f \n \r \t, every other control
# character and DEL as \u00xx in lowercase hex, everything else literal.
# ConvertTo-Json cannot be used: 5.1 escapes < > & ' and 7 does not.
function ConvertTo-StrideJsonString {
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if ($code -eq 34) { [void]$sb.Append('\"') }
        elseif ($code -eq 92) { [void]$sb.Append('\\') }
        elseif ($code -eq 8) { [void]$sb.Append('\b') }
        elseif ($code -eq 12) { [void]$sb.Append('\f') }
        elseif ($code -eq 10) { [void]$sb.Append('\n') }
        elseif ($code -eq 13) { [void]$sb.Append('\r') }
        elseif ($code -eq 9) { [void]$sb.Append('\t') }
        elseif ($code -lt 32 -or $code -eq 127) { [void]$sb.Append(('\u{0:x4}' -f $code)) }
        else { [void]$sb.Append($ch) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-StrideJson {
    param($Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [string]) { return (ConvertTo-StrideJsonString $Value) }
    if (Test-StrideJsonNumber $Value) { return $Value.StrideJsonNumber }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [decimal]) {
        return $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($k in $Value.Keys) {
            [void]$parts.Add((ConvertTo-StrideJsonString ([string]$k)) + ':' + (ConvertTo-StrideJson $Value[$k]))
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [System.Array]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($v in $Value) { [void]$parts.Add((ConvertTo-StrideJson $v)) }
        return '[' + ($parts -join ',') + ']'
    }
    return (ConvertTo-StrideJsonString ([string]$Value))
}

# The saved name, one '_' per Unicode code point outside A-Za-z0-9._- (a
# surrogate pair is one code point, as jq's explode sees it).
function Get-AttachmentSafeName {
    param($Filename)
    $name = ''
    if ($Filename -is [string]) { $name = $Filename }
    $cut = [Math]::Max($name.LastIndexOf('/'), $name.LastIndexOf('\'))
    if ($cut -ge 0) { $name = $name.Substring($cut + 1) }
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $name.Length) {
        $ch = $name[$i]
        if ([char]::IsHighSurrogate($ch) -and ($i + 1) -lt $name.Length -and [char]::IsLowSurrogate($name[$i + 1])) {
            [void]$sb.Append('_'); $i += 2; continue
        }
        if (($ch -ge [char]'0' -and $ch -le [char]'9') -or ($ch -ge [char]'A' -and $ch -le [char]'Z') -or
            ($ch -ge [char]'a' -and $ch -le [char]'z') -or $ch -eq [char]'-' -or $ch -eq [char]'.' -or $ch -eq [char]'_') {
            [void]$sb.Append($ch)
        } else {
            [void]$sb.Append('_')
        }
        $i++
    }
    $name = $sb.ToString().TrimStart([char]'.')
    if ($name.Length -gt 100) {
        $d = $name.LastIndexOf('.')
        if ($d -gt 0 -and ($name.Length - $d) -le 16) {
            $ext = $name.Substring($d)
            $name = $name.Substring(0, 100 - $ext.Length) + $ext
        } else {
            $name = $name.Substring(0, 100)
        }
    }
    if ($name.Length -eq 0) { $name = 'attachment' }
    return $name
}

# The id as jq's tostring renders it, when it passes the id rule; else ''.
function Get-AttachmentIdString {
    param($Id)
    $s = $null
    if ($Id -is [string]) { $s = $Id }
    elseif (Test-StrideJsonNumber $Id) {
        # A number id must be written as plain digits: jq 1.7 renders 1e3 as
        # "1E+3" where this half keeps the literal, so both halves refuse it.
        if ($Id.StrideJsonNumber -cmatch '\A[0-9]{1,64}\z') { $s = $Id.StrideJsonNumber }
    }
    if ($null -ne $s -and $s -cmatch '\A[A-Za-z0-9-]{1,64}\z') { return $s }
    return ''
}

function Get-AttachmentBudgetSeconds {
    $b = [string]$env:STRIDE_ATTACHMENT_BUDGET_SECONDS
    if ($b -cmatch '\A[0-9]{1,3}\z') {
        $n = [int]$b
        if ($n -le $script:AttachmentBudgetSeconds) { return $n }
    }
    return $script:AttachmentBudgetSeconds
}

function Test-AttachmentDirOk {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $false }
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
    return [bool]($item.PSIsContainer)
}

# Remove a task's attachment directory, manifest.json first. Called only after
# Test-AttachmentDirOk passed, so $Path is a real directory and not a link;
# [IO.Directory]::Delete does not follow links inside it on either edition.
function Remove-AttachmentTaskDir {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    try { [System.IO.File]::Delete((Join-Path $Path 'manifest.json')) } catch { }
    try { [System.IO.Directory]::Delete($Path, $true) } catch { }
}

# Write text as UTF-8 without a BOM, staged in $Dir and renamed onto $Dest.
function Write-AttachmentFileAtomic {
    param([string]$Dir, [string]$Dest, [string]$Text)
    $tmp = Join-Path $Dir ('.stage.{0}' -f ([System.IO.Path]::GetRandomFileName()))
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Dest -Force -ErrorAction Stop
        return $true
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        return $false
    }
}

# One GET. Returns the manifest reason, or $null when the body was saved to
# $PartPath with exactly $Size bytes. The token travels only in this request's
# header; a 3xx is not followed.
function Invoke-AttachmentRequest {
    param([string]$Url, [string]$Token, [string]$PartPath, [decimal]$Size, [int]$TimeoutMs, [DateTime]$Deadline)
    $resp = $null
    $stream = $null
    $out = $null
    try {
        # Windows PowerShell 5.1 on an older .NET may not offer TLS 1.2 by
        # default, and the hosted API requires it. Adding it is harmless on 7.
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
        } catch { }
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'curl/8.0 (stride-hook.ps1)'
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        if ($Token) { $req.Headers.Add('Authorization', "Bearer $Token") }
        try {
            $resp = $req.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $code = [int]$_.Exception.Response.StatusCode
                $_.Exception.Response.Close()
                return ('http_{0}' -f $code)
            }
            if ($_.Exception.Status -eq [System.Net.WebExceptionStatus]::Timeout -or
                [DateTime]::UtcNow -ge $Deadline) { return 'time_budget' }
            return 'transport'
        }
        $code = [int]$resp.StatusCode
        if ($code -ne 200) { return ('http_{0}' -f $code) }
        if ($resp.ContentLength -gt 0 -and [decimal]$resp.ContentLength -gt $Size) { return 'size_mismatch' }
        $stream = $resp.GetResponseStream()
        $out = [System.IO.File]::Open($PartPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
        $buf = New-Object byte[] 65536
        $total = [decimal]0
        while ($true) {
            # Each read is held to what is left of the budget, so a server that
            # drips bytes cannot stretch one request past the deadline.
            $waitMs = [int][Math]::Floor(($Deadline - [DateTime]::UtcNow).TotalMilliseconds)
            if ($waitMs -le 0) { $req.Abort(); return 'time_budget' }
            $pending = $stream.ReadAsync($buf, 0, $buf.Length)
            if (-not $pending.Wait($waitMs)) { $req.Abort(); return 'time_budget' }
            $n = $pending.Result
            if ($n -le 0) { break }
            $total += $n
            if ($total -gt $Size) { return 'size_mismatch' }
            $out.Write($buf, 0, $n)
            if ([DateTime]::UtcNow -ge $Deadline) { return 'time_budget' }
        }
        if ($total -ne $Size) { return 'size_mismatch' }
        return $null
    } catch {
        # A read that ran past the budget surfaces as an IOException or a
        # WebException depending on the host; the clock decides, not the type.
        if ([DateTime]::UtcNow -ge $Deadline) { return 'time_budget' }
        return 'transport'
    } finally {
        if ($out) { $out.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($resp) { $resp.Close() }
    }
}

# Download every attachment the proven claim lists. $TaskText is the RAW text
# of the claim's `data` object (never the canonical response file). Never
# throws, never writes to stdout.
function Invoke-TaskAttachmentDownload {
    param([string]$TaskText)
    try {
        $task = ConvertFrom-StrideJsonText $TaskText
    } catch {
        return
    }
    if (-not ($task -is [System.Collections.IDictionary])) { return }
    $stemObj = [pscustomobject]@{ identifier = $task['identifier']; id = $null }
    $tid = $null
    if ((Test-StrideJsonNumber $task['id']) -and ($task['id'].StrideJsonNumber -cmatch '\A[0-9]{1,20}\z')) { $tid = $task['id'].StrideJsonNumber }
    elseif (($task['id'] -is [string]) -and ($task['id'] -cmatch '\A[0-9]{1,20}\z')) { $tid = $task['id'] }
    # Get-TaskFileStem takes ints; the stem is the identifier, else the id text.
    $stem = ''
    if (($task['identifier'] -is [string]) -and ($task['identifier'] -cmatch '\A[A-Za-z0-9_-]{1,64}\z')) { $stem = $task['identifier'] }
    elseif ($null -ne $tid) { $stem = [string]$tid }
    if (-not $stem) { return }
    $root = Join-Path $ProjectDir '.stride'
    $adir = Join-Path $root 'attachments'
    $tdir = Join-Path $adir $stem
    $list = @()
    if ($task.Contains('attachments') -and ($task['attachments'] -is [System.Array])) { $list = $task['attachments'] }
    if (-not (Test-AttachmentDirOk $root) -or -not (Test-AttachmentDirOk $adir) -or -not (Test-AttachmentDirOk $tdir)) {
        if ($list.Count -gt 0) {
            [Console]::Error.WriteLine(('stride: attachments {0}: a .stride, .stride/attachments or task directory is a symlink or not a directory; nothing written' -f $stem))
        }
        return
    }
    if ($list.Count -eq 0) {
        # No attachments: create nothing. A directory left by an EARLIER claim
        # of this task is removed, manifest first, so its manifest can never
        # describe this claim.
        Remove-AttachmentTaskDir $tdir
        return
    }

    # The plan: the five pre-download checks, in the contract's order.
    $entries = New-Object System.Collections.ArrayList
    $accepted = 0
    $acceptedBytes = [decimal]0
    foreach ($raw in $list) {
        $o = New-Object System.Collections.Specialized.OrderedDictionary
        if ($raw -is [System.Collections.IDictionary]) { $o = $raw }
        $sid = Get-AttachmentIdString $o['id']
        $path = $null
        $url = $o['download_url']
        if ($null -ne $tid -and ($url -is [string]) -and
            ($url -cmatch ('\A/api/tasks/' + $tid + '/attachments/[0-9]{1,20}\z'))) { $path = $url }
        $size = Get-StrideJsonInteger $o['byte_size']
        if ($null -ne $size -and $size -lt 0) { $size = $null }
        $reason = $null
        if (-not $sid) { $reason = 'unsafe_id' }
        elseif ($null -eq $path) { $reason = 'unsafe_url' }
        elseif ($null -eq $size -or $size -gt $script:AttachmentFileBytes) { $reason = 'too_large' }
        elseif ($accepted -ge $script:AttachmentMaxFiles) { $reason = 'count_cap' }
        elseif (($acceptedBytes + $size) -gt $script:AttachmentTotalBytes) { $reason = 'total_cap' }
        $local = $null
        $status = 'skipped'
        if ($null -eq $reason) {
            $local = $sid + '-' + (Get-AttachmentSafeName $o['filename'])
            $status = 'pending'
            $accepted++
            $acceptedBytes += $size
        }
        $sha = $o['sha256']
        $e = New-Object System.Collections.Specialized.OrderedDictionary
        $e['id'] = $o['id']
        $e['filename'] = $o['filename']
        $e['local_file'] = $local
        $e['content_type'] = $o['content_type']
        $e['byte_size'] = $o['byte_size']
        $e['sha256'] = $sha
        $e['comment_id'] = $o['comment_id']
        $e['uploaded_at'] = $o['uploaded_at']
        $e['download_path'] = $path
        $e['status'] = $status
        $e['reason'] = $reason
        [void]$entries.Add([pscustomobject]@{ Entry = $e; Size = $size })
    }

    try {
        if (-not (Test-Path -LiteralPath $adir)) { New-Item -ItemType Directory -Force -Path $adir -ErrorAction Stop | Out-Null }
    } catch {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not create .stride/attachments; nothing written' -f $stem))
        return
    }
    if (-not (Test-AttachmentDirOk $adir)) { return }
    # A .gitignore that is a link is removed rather than renamed onto (a move
    # onto a link to a directory would put the stage file INTO that
    # directory); one that is a directory refuses the run. The bash twin's rule.
    $gitignore = Join-Path $adir '.gitignore'
    $giItem = Get-Item -LiteralPath $gitignore -Force -ErrorAction SilentlyContinue
    if ($null -ne $giItem -and ($giItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        try { [System.IO.File]::Delete($gitignore) } catch { }
        if (Get-Item -LiteralPath $gitignore -Force -ErrorAction SilentlyContinue) {
            try { [System.IO.Directory]::Delete($gitignore) } catch { }
        }
    }
    if ((Test-Path -LiteralPath $gitignore) -and -not (Test-Path -LiteralPath $gitignore -PathType Leaf)) {
        [Console]::Error.WriteLine(('stride: attachments {0}: .stride/attachments/.gitignore is not a regular file; nothing downloaded' -f $stem))
        return
    }
    if (-not (Write-AttachmentFileAtomic -Dir $adir -Dest $gitignore -Text "*`n")) {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not write .stride/attachments/.gitignore; nothing downloaded' -f $stem))
        return
    }
    # A re-claim replaces the directory, the old manifest FIRST, so a reader
    # never sees a manifest naming files that are already gone.
    Remove-AttachmentTaskDir $tdir
    try {
        New-Item -ItemType Directory -Path $tdir -ErrorAction Stop | Out-Null
    } catch {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not create the task directory; nothing downloaded' -f $stem))
        return
    }
    if (-not (Test-AttachmentDirOk $tdir)) { return }

    # The URL and token come from .stride_auth.md only. Plain http is allowed
    # only for a loopback API URL; anything else, or no token, fetches nothing.
    $auth = Read-HeartbeatAuth
    $api = $auth.Url
    $token = $auth.Token
    $apiOk = $false
    if ($api -cmatch '\Ahttps://.') { $apiOk = $true }
    elseif ($api -cmatch '\Ahttp://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]*)?\z') { $apiOk = $true }
    if (-not $token) { $apiOk = $false }
    $budget = Get-AttachmentBudgetSeconds
    # The manifest reports the contract budget; the deadline is ALSO held
    # inside the host's 300 s hook timeout (hooks/hooks.json), measured from
    # this hook's start, because a hook killed mid-download loses its stdout.
    $left = 285 - [int][Math]::Floor(([DateTime]::UtcNow - $script:HookStartUtc).TotalSeconds)
    if ($left -gt $budget) { $left = $budget }
    $deadline = [DateTime]::UtcNow.AddSeconds($left)
    foreach ($item in $entries) {
        $e = $item.Entry
        if ($e['status'] -ne 'pending') { continue }
        $leftMs = [int][Math]::Floor(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if ($leftMs -le 0) { $e['status'] = 'skipped'; $e['reason'] = 'time_budget'; $e['local_file'] = $null; continue }
        $part = Join-Path $tdir ('.part.{0}' -f ([System.IO.Path]::GetRandomFileName()))
        $reason = 'transport'
        if ($apiOk) {
            $reason = Invoke-AttachmentRequest -Url ($api + $e['download_path']) -Token $token -PartPath $part `
                -Size $item.Size -TimeoutMs $leftMs -Deadline $deadline
        }
        if ($null -eq $reason) {
            $want = $e['sha256']
            $got = ''
            try { $got = (Get-FileHash -LiteralPath $part -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant() } catch { $got = '' }
            if (-not ($want -is [string]) -or -not $got -or ($got -cne $want)) { $reason = 'sha256_mismatch' }
        }
        if ($null -eq $reason) {
            try {
                Move-Item -LiteralPath $part -Destination (Join-Path $tdir $e['local_file']) -Force -ErrorAction Stop
                $e['status'] = 'downloaded'
                continue
            } catch { $reason = 'transport' }
        }
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        $e['status'] = 'failed'; $e['reason'] = $reason; $e['local_file'] = $null
    }

    $taskMeta = New-Object System.Collections.Specialized.OrderedDictionary
    if (Test-StrideJsonNumber $task['id']) { $taskMeta['id'] = $task['id'] } else { $taskMeta['id'] = $null }
    if ($task['identifier'] -is [string]) { $taskMeta['identifier'] = $task['identifier'] } else { $taskMeta['identifier'] = $null }
    $caps = New-Object System.Collections.Specialized.OrderedDictionary
    $caps['file_bytes'] = $script:AttachmentFileBytes
    $caps['files'] = $script:AttachmentMaxFiles
    $caps['total_bytes'] = $script:AttachmentTotalBytes
    $caps['budget_seconds'] = $budget
    $manifest = New-Object System.Collections.Specialized.OrderedDictionary
    $manifest['manifest_version'] = 1
    $manifest['task'] = $taskMeta
    $manifest['caps'] = $caps
    $manifest['attachments'] = [object[]]@($entries | ForEach-Object { $_.Entry })
    if (-not (Write-AttachmentFileAtomic -Dir $tdir -Dest (Join-Path $tdir 'manifest.json') -Text ((ConvertTo-StrideJson $manifest) + "`n"))) {
        [Console]::Error.WriteLine(('stride: attachments {0}: could not write manifest.json' -f $stem))
        return
    }
    $ok = @($entries | Where-Object { $_.Entry['status'] -eq 'downloaded' }).Count
    $sk = @($entries | Where-Object { $_.Entry['status'] -eq 'skipped' }).Count
    $fl = @($entries | Where-Object { $_.Entry['status'] -eq 'failed' }).Count
    [Console]::Error.WriteLine(('stride: attachments {0}: {1} downloaded, {2} skipped, {3} failed' -f $stem, $ok, $sk, $fl))
}

# --- (D515) The claim reply inside a claim command's mixed output ---
# The twin of the same section in stride-hook.sh, whose comments hold the
# reasons: find the one claim reply in what THIS call printed, before anything
# reads it, and warn when the claim ends without its id. Never reads the
# canonical response file, which survives across calls.

# Byte-identical to STRIDE_CLAIM_WARNING in stride-hook.sh.
$script:StrideClaimWarning = "Stride: the hook could not save a claim id from this claim command. If the claim succeeded, it gets no heartbeats and no step events, so it can expire during the work, and its .stride/.task-<IDENTIFIER>.json may be missing. To repair it, check that TASK_ID in .stride-env-cache is this task's id, then append TASK_CLAIM_ID='<claim_id>' there with the claim_id from this claim's own reply, only if it is a whole number (digits only). Next time, let the claim command print nothing but the reply."

# Walks the object whose first key opens after part $Index of the text split on
# `"`. Returns the part it closes in and the offset just past it; Part is 0
# when it is not JSON and -1 when the text ends first.
function Find-ClaimObjectEnd {
    param([string[]]$Parts, [int]$Index)
    $last = $Parts.Count - 1
    $depth = 1
    $k = $Index
    while ($true) {
        # A string: parts $k+1 on, up to the first quote that is not escaped.
        for ($k++; $k -lt $last; $k++) {
            if ($Parts[$k].IndexOf([char]10) -ge 0) { return @{ Part = 0; End = 0; At = $k } }
            $slashes = $Parts[$k].Length - $Parts[$k].TrimEnd([char]92).Length
            if ($slashes % 2 -eq 0) { break }
        }
        if ($k -ge $last) { return @{ Part = -1; End = 0; At = $k } }
        $k++
        $t = $Parts[$k]
        if ($t -cnotmatch '\A[ \t\r\n]*[\]:,}]') {
            $atEnd = ($k -eq $last -and $t -cmatch '\A[ \t\r\n]*\z')
            return @{ Part = $(if ($atEnd) { -1 } else { 0 }); End = 0; At = $k }
        }
        for ($j = 0; $j -lt $t.Length; $j++) {
            $c = $t[$j]
            if ($c -eq '{' -or $c -eq '[') { $depth++ }
            elseif ($c -eq '}' -or $c -eq ']') {
                $depth--
                if ($depth -eq 0) { return @{ Part = $k; End = $j + 1; At = $k } }
            }
            elseif ("-+0123456789.eEtrufalsn:, `t`r`n".IndexOf($c) -lt 0) { return @{ Part = 0; End = 0; At = $k } }
        }
        if ($k -ge $last) { return @{ Part = -1; End = 0; At = $k } }
        if ($t -cnotmatch '[{,:\[][ \t\r\n]*\z') { return @{ Part = 0; End = 0; At = $k } }
    }
}

# Every top-level JSON object in the text, raw, and whether one was broken.
# An object inside a broken or cut-off one is never returned.
function Get-ClaimJsonObject {
    param([string]$Text)
    $parts = $Text.Split([char]34)
    $found = @()
    $cut = $false
    $strict = $false
    $spent = 0
    $limit = 20 * $parts.Count
    $i = 0
    while ($i -lt $parts.Count - 1) {
        $m = [regex]::Match($parts[$i], '\{[ \t\r\n]*\z')
        if ($m.Success) {
            $pre = $parts[$i].Substring(0, $m.Index)
            $lineStart = if ($pre) { $pre.EndsWith("`n", [StringComparison]::Ordinal) } else { $i -eq 0 }
            $nested = ($pre -cmatch '[:,\[][ \t\r\n]*\z' -and $pre -cmatch '\A[\]\[{},:+0-9.eEtrufalsn \t\r\n-]*\z')
            if ($nested) { $strict = $true; $cut = $true }
            elseif ($lineStart -or -not $strict) {
                $end = Find-ClaimObjectEnd -Parts $parts -Index $i
                if ($end.Part -gt 0 -and $parts[$end.Part].Substring($end.End) -cmatch '\A[ \t\r\n]*[\]},:]') {
                    $strict = $true
                    $cut = $true
                    $parts[$end.Part] = $parts[$end.Part].Substring($end.End)
                    $i = $end.Part
                    continue
                }
                if ($end.Part -gt 0) {
                    $raw = @($parts[$i].Substring($m.Index))
                    if ($end.Part - $i -gt 1) { $raw += $parts[($i + 1)..($end.Part - 1)] }
                    $raw += $parts[$end.Part].Substring(0, $end.End)
                    $found += ($raw -join '"')
                    $parts[$end.Part] = $parts[$end.Part].Substring($end.End)
                    $i = $end.Part
                    continue
                }
                $strict = $true
                $cut = $true
                # A failed walk may read far, so stop once such walks have read
                # the text 20 times over.
                $spent += $end.At - $i
                if ($spent -gt $limit) { break }
            }
        }
        $i++
    }
    return @{ Objects = $found; Cut = $cut }
}

# A named member of a parsed object, or $null when it is absent. The names are
# piped because {} has none, and the comma keeps a one-item array an array.
function Get-ClaimMember {
    param($Object, [string]$Name)
    if ($Object -isnot [PSCustomObject]) { return $null }
    if (@($Object.PSObject.Properties | ForEach-Object { $_.Name }) -cnotcontains $Name) { return $null }
    if ($Object.$Name -is [array]) { return , $Object.$Name }
    return $Object.$Name
}

# Whether the object reports an error: a null, false or empty member does not.
function Test-ClaimFailed {
    param($Object)
    foreach ($name in @('error', 'errors')) {
        $v = Get-ClaimMember $Object $name
        if ($null -eq $v -or (($v -is [bool] -or $v -is [string]) -and -not $v)) { continue }
        if ($v -is [array] -and $v.Count -eq 0) { continue }
        if ($v -is [PSCustomObject] -and @($v.PSObject.Properties).Count -eq 0) { continue }
        return $true
    }
    return $false
}

function Test-ClaimNumber {
    param($Value)
    return (($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or ($Value -is [decimal]))
}

# Reads a claim command's whole output. Kind is one of reply (it carries a
# claim_id), reply-old (an older server's), refused (the server's error body)
# and unreadable; Raw is the JSON to keep; Clean says the output was that one
# document and nothing else.
function Get-ClaimOutputKind {
    param([string]$Text)
    $doc = $null
    $clean = $false
    if ($Text -and $Text.Trim()) { try { $doc = $Text | ConvertFrom-Json; $clean = $true } catch { $clean = $false } }
    # The pipeline unwraps a one-item array, which jq does not read as a reply.
    if ($clean -and $Text.TrimStart().StartsWith('[', [StringComparison]::Ordinal)) {
        return @{ Kind = 'unreadable'; Raw = ''; Clean = $false; ClaimId = '' }
    }
    if ($clean) {
        $kind = 'unreadable'
        $dataId = Get-ClaimMember (Get-ClaimMember $doc 'data') 'id'
        $bareId = Get-ClaimMember $doc 'id'
        $cid = Get-ClaimMember $doc 'claim_id'
        if ($null -ne $cid -and ($null -ne $dataId -or $null -ne $bareId)) { $kind = 'reply' }
        elseif ($null -ne $dataId) { $kind = 'reply-old' }
        elseif ($null -eq $bareId -and $null -eq $cid -and (Test-ClaimFailed $doc)) { $kind = 'refused' }
        return @{ Kind = $kind; Raw = $Text; Clean = $true; ClaimId = [string]$cid }
    }
    # Mixed output is judged more strictly than a lone document; see the bash
    # twin. The same reply printed twice is one reply, and an error body after
    # the reply means the reply is not this call's.
    $none = @{ Kind = 'unreadable'; Raw = ''; Clean = $false; ClaimId = '' }
    $scan = Get-ClaimJsonObject -Text $Text
    $reply = $null
    $replyKey = ''
    $lastError = $null
    $refusedLast = $false
    foreach ($raw in $scan.Objects) {
        $o = $null
        $refusedLast = $false
        try { $o = $raw | ConvertFrom-Json } catch { continue }
        $id = Get-ClaimMember (Get-ClaimMember $o 'data') 'id'
        $cid = Get-ClaimMember $o 'claim_id'
        if ((Test-ClaimNumber $id) -and
            ((Test-ClaimNumber $cid) -or ((Get-ClaimMember (Get-ClaimMember $o 'hook') 'name') -ceq 'before_doing'))) {
            $key = "$id $cid"
            if ($null -ne $reply -and $key -cne $replyKey) { return $none }
            if ($null -eq $reply) {
                $replyKey = $key
                $reply = @{ Kind = $(if ($null -eq $cid) { 'reply-old' } else { 'reply' }); Raw = $raw; Clean = $false; ClaimId = [string]$cid }
            }
            $lastError = $null
        } elseif ($null -eq $cid -and (Test-ClaimFailed $o)) {
            $lastError = $raw
            $refusedLast = $true
        }
    }
    if ($null -ne $reply) { if ($null -eq $lastError) { return $reply } else { return $none } }
    if ($refusedLast -and -not $scan.Cut) { return @{ Kind = 'refused'; Raw = $lastError; Clean = $false; ClaimId = '' } }
    return $none
}

# The file the host moved this call's large output to, or ''. Only a notice that
# OPENS the output is believed; its words are read as loosely as
# Get-PersistedOutputText reads them.
function Get-ClaimPersistedOutputFile {
    param([string]$Text)
    foreach ($line in ($Text -split "`n")) {
        if ($line -cmatch '\A[ \t]*(<persisted-output>)?[ \t\r]*\z') { continue }
        if ($line -match '\A[^/\\]*saved to[^/\\]*?(/.*?|[A-Za-z]:[\\/].*?)"?[ \t\r]*\z') {
            $path = $Matches[1]
            if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        }
        return ''
    }
    return ''
}

# Sets $script:ClaimOutputKind and returns the hook input to use from here on:
# the same input, or one holding the claim reply alone when other text
# surrounded it. The identity gate is untouched and still decides; a reply read
# out of a saved-output file sets $script:ClaimFromFile, because the input then
# no longer shows the notice that makes the gate ask for a named identifier.
$script:ClaimOutputKind = ''
$script:ClaimFromFile = $false
$script:ClaimWarningDue = $false
function Convert-ClaimHookInput {
    param([string]$InputJson)
    $script:ClaimOutputKind = 'unreadable'
    $in = $InputJson | ConvertFrom-Json
    $resp = Get-ClaimMember $in 'tool_response'
    $text = ''
    if ($resp -is [string]) { $text = $resp }
    elseif ($resp -is [PSCustomObject]) {
        if (@($resp.PSObject.Properties | ForEach-Object { $_.Name }) -ccontains 'stdout') { $text = ConvertTo-OwnCallText -Value $resp.stdout }
        else { $text = $resp | ConvertTo-Json -Depth 100 -Compress -WarningAction SilentlyContinue }
    }
    if (-not $text) { return $InputJson }
    $file = Get-ClaimPersistedOutputFile -Text $text
    if ($file) {
        $script:ClaimFromFile = $true
        $text = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
    }
    $found = Get-ClaimOutputKind -Text $text
    if ($found.Kind -ceq 'reply') {
        # A new claim always has a new id: the cached one means the command
        # printed an earlier claim's reply and none of its own.
        $known = (Read-HeartbeatCache).ClaimId
        if ($known -and $known -ceq $found.ClaimId) { $found = @{ Kind = 'unreadable'; Raw = ''; Clean = $false; ClaimId = '' } }
    }
    if ($found.Clean) {
        $script:ClaimOutputKind = $found.Kind
        if (-not $file) { return $InputJson }
    }
    $in.tool_response = [PSCustomObject]@{ stdout = $found.Raw }
    $new = $in | ConvertTo-Json -Depth 100 -Compress -WarningAction SilentlyContinue
    $script:ClaimOutputKind = $found.Kind
    return $new
}

# Whether this claim ends without its id in the env cache.
function Test-ClaimIdLost {
    param([string]$ClaimId)
    if ($script:ClaimOutputKind -ceq 'reply-old' -or $script:ClaimOutputKind -ceq 'refused') { return $false }
    return (-not ($ClaimId -and (Read-HeartbeatCache).ClaimId -ceq $ClaimId))
}

# The section's JSON with the warning added at its root, or the warning alone
# when no section printed.
function Add-ClaimWarningJson {
    param([string]$SectionJson)
    $head = '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"' + $script:StrideClaimWarning +
        '"},"systemMessage":"' + $script:StrideClaimWarning + '"'
    if ($SectionJson.StartsWith('{', [StringComparison]::Ordinal)) { return ($head + ',' + $SectionJson.Substring(1)) }
    return ($head + '}')
}

# (W1609) Persist THIS call's response to the canonical file before the claim
# env-cache refresh reads it, so a valid current stdout overwrites any stale
# prior-call file (no staleness regression) and a truncated stdout leaves an
# out-of-band copy intact.
if ($Phase -eq 'post') {
    # (D515) First take the claim reply out of whatever else the command printed.
    if ($HookName -eq 'before_doing') {
        try { $Input = Convert-ClaimHookInput -InputJson $Input } catch { $script:ClaimOutputKind = 'unreadable' }
    }
    Save-CanonicalResponse -InputJson $Input
}

# --- Environment variable caching ---
# After a successful claim (before_doing), extract task metadata from the API
# response and cache it. All subsequent hooks load the cache so .stride.md
# commands can reference $TASK_IDENTIFIER, $TASK_TITLE, etc.

if ($HookName -eq 'before_doing') {
    try {
        $taskJson = $null

        # (D118/W1609) Fast path — prefer the untruncated canonical response
        # file. Falls through to the tool_response parse below when it is absent
        # or does not carry a task object.
        $canon = Read-CanonicalResponse
        if ($null -ne $canon) {
            # Piped, not .Properties.Name: a number, true or {} has no
            # properties, and strict mode then skipped this whole block, so an
            # earlier claim's id stayed in the cache (D515).
            $canonProps = @($canon.PSObject.Properties | ForEach-Object { $_.Name })
            if (($canonProps -contains 'data') -and $canon.data -and
                ($canon.data.PSObject.Properties.Name -contains 'id') -and $canon.data.id) {
                $taskJson = $canon.data
            } elseif (($canonProps -contains 'id') -and $canon.id) {
                $taskJson = $canon
            }
        }

        $json = $Input | ConvertFrom-Json
        $response = Get-ClaimMember $json 'tool_response'
        if (-not $taskJson -and $response) {
            $responseProps = @($response.PSObject.Properties | ForEach-Object { $_.Name })

            # Shape 1: host wraps API JSON inside tool_response.stdout as a string
            if ($response -is [PSCustomObject] -and $responseProps -contains 'stdout') {
                try {
                    $innerObj = $response.stdout | ConvertFrom-Json
                    if ($innerObj.data -and $innerObj.data.id) {
                        $taskJson = $innerObj.data
                    } elseif ($innerObj.id) {
                        $taskJson = $innerObj
                    }
                } catch {
                    # stdout not parseable — fall through
                }
            }

            # Shape 2: tool_response is a JSON-encoded string
            if (-not $taskJson -and $response -is [string]) {
                try {
                    $responseObj = $response | ConvertFrom-Json
                    if ($responseObj.data -and $responseObj.data.id) {
                        $taskJson = $responseObj.data
                    } elseif ($responseObj.id) {
                        $taskJson = $responseObj
                    }
                } catch {
                    # Response not parseable JSON — skip caching
                }
            }

            # Shape 3: tool_response is raw API JSON object. Guard property access
            # by name first — under Set-StrictMode Latest, reading a non-existent
            # property (e.g. .data on the stdout-wrapper object) throws, which
            # would otherwise abort the whole caching block before the
            # persisted-output fallback and base-ref refresh run.
            if (-not $taskJson -and $response -is [PSCustomObject]) {
                if (($responseProps -contains 'data') -and $response.data -and $response.data.id) {
                    $taskJson = $response.data
                } elseif (($responseProps -contains 'id') -and $response.id) {
                    $taskJson = $response
                }
            }

            # Shape 4: persisted-output file fallback (W1087, mirrors the bash
            # Shape 4). When the claim response is large, Copilot writes the tool
            # output to a file and leaves only a "Full output saved to: <absolute
            # path>" notice in stdout. Recover the API JSON by reading that file.
            # The path is harness-controlled, so require an existing regular file
            # and parse it with ConvertFrom-Json only — never invoke, dot-source,
            # or write to it.
            if (-not $taskJson) {
                $notice = $null
                if ($response -is [PSCustomObject] -and $responseProps -contains 'stdout') {
                    $notice = $response.stdout
                } elseif ($response -is [string]) {
                    $notice = $response
                }
                if ($notice -and ($notice -imatch 'saved to')) {
                    # Keep the path from its first "/" to end of the notice line so
                    # a path containing spaces survives; tolerate a wrapping quote.
                    $noticeLine = ($notice -split "`n" | Where-Object { $_ -imatch 'saved to' } | Select-Object -First 1)
                    if ($noticeLine) {
                        $persistPath = '/' + ($noticeLine -replace '^[^/]*/', '')
                        $persistPath = ($persistPath.TrimEnd()) -replace '"$', ''
                        if (Test-Path -LiteralPath $persistPath -PathType Leaf) {
                            try {
                                $persistObj = (Get-Content -LiteralPath $persistPath -Raw -ErrorAction SilentlyContinue) | ConvertFrom-Json
                                # Guard property access by name (StrictMode) so an
                                # id-only persisted payload caches identity lines
                                # rather than throwing and falling through.
                                $persistProps = $persistObj.PSObject.Properties.Name
                                if (($persistProps -contains 'data') -and $persistObj.data -and $persistObj.data.id) {
                                    $taskJson = $persistObj.data
                                } elseif (($persistProps -contains 'id') -and $persistObj.id) {
                                    $taskJson = $persistObj
                                }
                            } catch {
                                # persisted file not parseable JSON — fall through
                            }
                        }
                    }
                }
            }
        }

        # (D142) This block refreshes IDENTITY only. TASK_BASE_REF is
        # deliberately NOT written here: the ## before_doing section has not run
        # yet, and its `git pull` moves HEAD — a base captured now would anchor
        # the diff at the PRE-pull commit and span another clone's pulled work
        # (D132/W1678). Invoke-FinalizeBeforeDoing writes the base (and the dirty
        # baseline) after the section finishes. The claim-time dirty-baseline
        # snapshot is likewise gone: it must hash against the post-pull tree, not
        # claim time.
        # A `data` list is no task: .id reads through it, so check the type (D515).
        if ($taskJson -is [PSCustomObject]) {
            # (W2537) The claimed task file, written only when THIS call proves
            # the response is its own -- the twin of the bash gate, which
            # explains why: the canonical file read first above outlives the
            # call that wrote it. The id in this call's own response must be
            # the resolved id; a saved-output notice counts as this call's own
            # response but must also be matched by an identifier the command
            # named; and every identifier the command names must come back.
            # Its own try, so nothing here can skip the cache write below.
            try {
                $own = Get-ClaimOwnCall -InputJson $Input
                $ownTask = $null
                $ownId = ''
                if ($own) { $ownTask = Get-ClaimTaskObject -Obj $own.Obj }
                if ($ownTask) { $ownId = [string]$ownTask.id }
                $resId = ''
                if (($taskJson.PSObject.Properties.Name -contains 'id') -and $null -ne $taskJson.id) { $resId = [string]$taskJson.id }
                if ($ownId -and ($ownId -eq $resId) -and
                    (Test-ClaimIdentityProven -Task $ownTask -CommandText $Command -Require ([bool]($own.Persisted -or $script:ClaimFromFile)))) {
                    # (W3251, port of stride W3188) The claim's claim_id, kept
                    # as TASK_CLAIM_ID for the heartbeat - from THIS call's own
                    # response, and only once it proved the identity, as the
                    # bash twin does. It sits at the envelope root beside
                    # `hook`. Only a positive whole number counts.
                    $ownRoot = $own.Obj
                    if (($ownRoot -is [PSCustomObject]) -and
                        ($ownRoot.PSObject.Properties.Name -contains 'claim_id') -and
                        (($ownRoot.claim_id -is [int]) -or ($ownRoot.claim_id -is [long])) -and
                        ($ownRoot.claim_id -gt 0)) {
                        $script:TaskClaimId = [string]$ownRoot.claim_id
                        $script:TaskOwnerId = $ownId
                    }
                    $taskText = $null
                    if ($own.Text) {
                        if ([object]::ReferenceEquals($ownTask, $own.Obj)) {
                            # A bare task object: the whole response is the task.
                            $taskText = Get-TopLevelMemberJson -Text ('{"data":' + $own.Text + '}') -Name 'data'
                        } else {
                            $taskText = Get-TopLevelMemberJson -Text $own.Text -Name 'data'
                        }
                    } else {
                        # An object-shaped tool_response has no raw text: the one
                        # path that has to re-serialise.
                        $taskText = $ownTask | ConvertTo-Json -Depth 100 -Compress -WarningAction SilentlyContinue
                    }
                    # The scanner takes the FIRST top-level `data`, ConvertFrom-Json
                    # the last; write only text whose own id is the proven id, so a
                    # duplicate key cannot file one object under another's name.
                    $textObj = $null
                    if ($taskText) { try { $textObj = $taskText | ConvertFrom-Json } catch { $textObj = $null } }
                    if (($textObj -is [PSCustomObject]) -and ($textObj.PSObject.Properties.Name -contains 'id') -and
                        ([string]$textObj.id -eq $ownId)) {
                        $null = Write-TaskFile -Task $textObj -Text $taskText
                        # (W2526) The attachment list comes from this same proven
                        # text, and only when the host handed the response over
                        # as text: a re-serialised object-shaped response would
                        # not round-trip its values, so it downloads nothing.
                        if ($own.Text) { $script:AttachmentTaskText = $taskText }
                    } else {
                        [Console]::Error.WriteLine('stride-hook: the isolated task text does not carry the claimed id; no task file written')
                    }
                } elseif ($script:ClaimOutputKind -ceq 'reply-old' -or $script:ClaimOutputKind -ceq 'refused') {
                    # (D515) Any other kind gets the claim warning below, which
                    # also names the task file: one line for one cause.
                    [Console]::Error.WriteLine('stride-hook: this claim could not prove the response is its own task; no task file written')
                }
            } catch {
                [Console]::Error.WriteLine('stride-hook: the task file could not be written; continuing')
            }

                # (D494, a port of stride D280) Every value is server-supplied
                # and the bash twin reads this file too: flatten line terminators,
                # then single-quote escape exactly as bash's sq_escape does. The
                # loader below unquotes with ConvertFrom-ShSingleQuoted. A field
                # the server left out is an empty value, as in the bash twin.
                $cacheLines = @(
                    "TASK_ID=" + (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$(Get-ClaimMember $taskJson 'id')"))
                    "TASK_IDENTIFIER=" + (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$(Get-ClaimMember $taskJson 'identifier')"))
                    "TASK_TITLE=" + (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$(Get-ClaimMember $taskJson 'title')"))
                    "TASK_STATUS=" + (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$(Get-ClaimMember $taskJson 'status')"))
                    "TASK_COMPLEXITY=" + (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$(Get-ClaimMember $taskJson 'complexity')"))
                    "TASK_PRIORITY=" + (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$(Get-ClaimMember $taskJson 'priority')"))
                )
                # (W2994) The server's needs_review flag, read from this claim
                # response and nowhere else, as "true"/"false". Only a JSON
                # boolean is written: an older server that omits it gets an
                # empty value, which the diff gate reads as "upload"
                # (Test-TaskSkipsDiffUpload), as in the bash twin. The line is
                # ALWAYS written, after every task-text line: the loader is
                # last-write-wins, so a flag line smuggled into an earlier value
                # (a newline in the title) is never the one the gate reads. Read through
                # PSObject.Properties because StrictMode makes a missing
                # property an error.
                $nrProp = $taskJson.PSObject.Properties['needs_review']
                $nrValue = if ($nrProp -and $nrProp.Value -is [bool]) { "$($nrProp.Value)".ToLowerInvariant() } else { '' }
                $cacheLines += "TASK_NEEDS_REVIEW=" + (ConvertTo-ShSingleQuoted -Value $nrValue)
                if ($script:TaskClaimId -match '^[0-9]{1,18}\z') {
                    $cacheLines += "TASK_CLAIM_ID=" + (ConvertTo-ShSingleQuoted -Value $script:TaskClaimId)
                }
                # Identity lines ONLY — overwriting the whole cache here also
                # strips any inherited TASK_BASE_REF / TASK_DIRTY_BASELINE /
                # TASK_BASE_REF_TRUSTED from a previous task window.
                $null = Write-StrideStateFile -Dest $EnvCache -Text (($cacheLines -join "`n") + "`n")
                if (-not (Test-StrideDirOk)) {
                    # The claim's own commands still get its values, from these lines.
                    $script:ClaimCacheLines = $cacheLines
                    [Console]::Error.WriteLine('stride-hook: .stride is a link or not a folder, so it is not used and nothing is recorded')
                }
            } elseif (Test-Path $EnvCache) {
                # (W1086/D142) No parseable response and no usable persisted file:
                # keep the existing TASK_ identity lines (a later completion can
                # still recover TASK_ID) but STRIP the inherited TASK_BASE_REF
                # (and its trust marker) and TASK_DIRTY_BASELINE NOW — even if
                # this process dies before Invoke-FinalizeBeforeDoing rewrites
                # them, a base from a previous task or session must never survive
                # a claim.
                $preserved = @(Get-Content $EnvCache -Encoding UTF8 | Where-Object { $_ -notmatch '^TASK_BASE_REF=' -and $_ -notmatch '^TASK_BASE_REF_TRUSTED=' -and $_ -notmatch '^TASK_DIRTY_BASELINE=' -and $_ -notmatch '^TASK_CLAIM_ID=' })
                if ($preserved.Count -gt 0) {
                    $null = Write-StrideStateFile -Dest $EnvCache -Text (($preserved -join "`n") + "`n")
                } else {
                    Remove-Item -Force $EnvCache -ErrorAction SilentlyContinue
                }
            }

        # A claim always opens a new task window: clear the previous task's
        # snapshot and upload state (W1094 — a stale 2xx would suppress the
        # before_review self-heal retry) unconditionally.
        Remove-Item -Force (Join-Path $ProjectDir '.stride-changed-files.json') -ErrorAction SilentlyContinue
        Remove-Item -Force (Join-Path $ProjectDir '.stride-diff-upload-state') -ErrorAction SilentlyContinue
    } catch {
        # Caching failure is non-fatal
    }

    # (D515) Say so when this claim ends without its id: TASK_ID can still look
    # right (it may come from the canonical response file), which hid the loss.
    try { $script:ClaimWarningDue = Test-ClaimIdLost -ClaimId $script:TaskClaimId } catch { $script:ClaimWarningDue = $true }
}

# (W2147) Clear the loop state on a claim. The loop state belongs to the task
# window, and it is the one file whose staleness has teeth: it exists so a Stop
# gate can refuse to end a session on an un-followed completion, so a record
# left over from the PREVIOUS task would fire that gate on work that is already
# done. A claim is exactly the event that proves the completion was followed.
#
# The clear is UNCONDITIONAL. Preserving the record on a FAILED claim was
# implemented and then reverted upstream: the claim that fails most often is the
# one against an empty ready queue, which is how essentially every session ends.
# A record preserved there is byte-identical to one left by an agent that
# completed and never claimed at all, and none of the four keys can tell them
# apart. An over-eager clear costs only a missed gate, and missed is the safe
# side.
#
# DELIBERATELY OUTSIDE the caching block above rather than beside its
# .stride-changed-files.json / .stride-diff-upload-state siblings, which look
# unconditional but are not: they sit inside that block's `try`, and
# `$Input | ConvertFrom-Json` throws on an unparsable claim payload, so they are
# skipped exactly when a claim is malformed. Inheriting that placement would
# make this clear conditional too, and diverge from the bash twin. Do not
# "tidy" it back inside.
#
# The removal is best-effort but NOT silent: -ErrorAction SilentlyContinue
# swallows the failure with no other detectable signal, so the destination is
# re-tested and a surviving record is announced. Its siblings are cleared
# silently because their staleness is benign; this one's staleness is the whole
# point of the task.
if ($HookName -eq 'before_doing') {
    try {
        if (Test-Path -LiteralPath $LoopStateFile) {
            Remove-Item -LiteralPath $LoopStateFile -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $LoopStateFile) {
                [Console]::Error.WriteLine("stride-hook: could not clear the loop state at $LoopStateFile; a stale completion record remains")
            }
        }
    } catch { }
}

# (W2994) TASK_NEEDS_REVIEW is read only from the env cache the claim response
# wrote, never inherited from the parent process: clear any inherited value
# first, so a cache with no flag line (or no cache at all) means "upload".
[System.Environment]::SetEnvironmentVariable('TASK_NEEDS_REVIEW', $null, 'Process')

# Load cached env vars if available (all hooks benefit from this)
if ($script:ClaimCacheLines -or (Test-Path $EnvCache)) {
    $cacheText = $script:ClaimCacheLines
    if (-not $cacheText) { $cacheText = @(Get-Content $EnvCache -Encoding UTF8) }
    # (D494) Unquote exactly, joining a value the bash twin quoted across
    # lines. (D602) Only known names, each with one complete quoted value.
    foreach ($rec in (Get-EnvCacheRecords -Lines $cacheText)) {
        [System.Environment]::SetEnvironmentVariable($rec.Key, $rec.Value, 'Process')
    }
}

# (W2994, a port of stride W2993) Should this completion send no diff at all?
# True only when the server said the task needs no review: TASK_NEEDS_REVIEW is
# "false" (or "0", in any case) in the env cache the claim response wrote. An
# ABSENT or empty flag is NOT false: an older server never sends it, and
# treating that as "skip" would guess, so it uploads and the server's own
# discard rule decides. The flag is read only from that environment, never from
# task text. Mirror of stride-hook.sh's task_skips_diff_upload.
#
# -TaskId is the task being completed (the /complete URL's id). The cache holds
# ONE last-write-wins TASK_NEEDS_REVIEW, written beside TASK_ID by the same
# claim, so after a nested claim or a stale one (D127) the flag may be another
# task's. The skip is honoured only when the cache's TASK_ID is that task;
# otherwise this returns $false ("upload"), the safe default.
function Test-TaskSkipsDiffUpload {
    param([string]$TaskId)
    $v = [System.Environment]::GetEnvironmentVariable('TASK_NEEDS_REVIEW', 'Process')
    if (-not $v) { return $false }
    $cacheTask = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process')
    # A cache written by the bash twin quotes the id (TASK_ID='42'), and the
    # PowerShell loader keeps the quotes: strip the same end set before comparing.
    if ($cacheTask) { $cacheTask = $cacheTask.Trim([char[]]@(' ', "`t", "`n", "`r", "`v", "`f", "'")) }
    if (-not $TaskId -or $cacheTask -ne $TaskId) { return $false }
    # Blanks and single quotes are stripped from both ends only, never from the
    # middle - the same set the bash twin strips ([[:space:]] plus '). The bash
    # twin's cache writes the value in single quotes. -eq is case-insensitive.
    $v = $v.Trim([char[]]@(' ', "`t", "`n", "`r", "`v", "`f", "'"))
    return ($v -eq 'false' -or $v -eq '0')
}

# PUT the on-disk snapshot to /api/tasks/<id>/changed_files as the
# transport-encoded envelope {"changed_files":{"encoding":"base64",
# "data":"<b64>"}} so an edge request filter does not misread a unified code
# diff as an attack and drop the upload (D61). The raw file bytes are encoded
# directly so the wire body carries no recognizable source text. Returns the
# HTTP status code as a string ('000' on transport failure), warns on stderr
# for non-2xx, and never throws. (W2994) Deletes the snapshot file after a 2xx
# and keeps it otherwise. Mirror of stride-hook.sh's
# upload_changed_files_snapshot (W1094) — shared by Invoke-FinalizeAfterDoing
# and the before_review self-heal. Kept PowerShell 5.1-compatible: rather than
# -SkipHttpErrorCheck (7+ only), a non-2xx WebException is caught and its real
# status code recovered from the exception's Response so the self-heal still
# records the true outcome.
function Invoke-ChangedFilesUpload {
    param([string]$TaskId, [string]$ApiBase, [string]$Token)
    $snapshotPath = Join-Path $ProjectDir '.stride-changed-files.json'
    $httpCode = '000'
    try {
        # (D602) What a link of that name points at is never read as the diff.
        if (Test-StrideLink -Path $snapshotPath) { throw 'the snapshot is a link' }
        if (-not (Test-StrideDirOk)) { throw '.stride is not used' }
        $bytes = [System.IO.File]::ReadAllBytes($snapshotPath)
        # D67: defensively strip the hook's OWN root artifacts from the snapshot
        # before upload. The bash capture already excludes them, but this ps1
        # may PUT a snapshot produced by an older/unfiltered capture or one that
        # was committed into the repo. Match only the exact repo-root paths — a
        # same-named file in a subdirectory has a path prefix and is kept. Only
        # re-encode when an artifact was actually dropped, so an already-clean
        # snapshot uploads byte-for-byte as before; an unparseable snapshot
        # falls through to the raw bytes unchanged.
        try {
            $entries = @([System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json)
            # (W1516) Alongside the D67 self-artifact exclusion, drop entries
            # that were already dirty at claim time AND whose content is
            # unchanged since — pre-existing, task-untouched edits. A baselined
            # path whose CURRENT git hash differs (the task edited it further) is
            # kept, as is any path absent from the baseline.
            $baselineMap = Get-ClaimDirtyBaselineMap
            # (D142) Paths that differ between TASK_BASE_REF and HEAD are
            # COMMITTED task work — the task's auto-commit contains them, so the
            # baseline filter below must never drop them (D137 silently lost 4
            # tracked edits and an untracked migration whose content matched
            # their claim-time hashes after the auto-commit).
            $committedRange = @()
            $cfBase = [System.Environment]::GetEnvironmentVariable('TASK_BASE_REF', 'Process')
            if ($cfBase) {
                try {
                    $committedRange = @(& git -C $ProjectDir diff --name-only $cfBase HEAD 2>$null)
                    if ($LASTEXITCODE -ne 0) { $committedRange = @() }
                } catch {
                    $committedRange = @()
                }
            }
            $filtered = @($entries | Where-Object {
                $p = $_.path
                if ($p -eq '.stride-env-cache' -or $p -eq '.stride-diff-upload-state' -or $p -eq '.stride-changed-files.json') { return $false }
                # (W1609) Hard-exclude the whole root .stride/ state directory
                # (orchestrator marker, the .last-api-response.json capture) —
                # mirrors stride-hook.sh's `$0 !~ /^\.stride\//`.
                if ($p -match '^\.stride/') { return $false }
                # (D602) The credentials file at any depth, in any letter case. git
                # quotes a path with special characters, so a quote may follow it.
                if ($p -match '(^"?|/)\.stride_auth\.md"?\z') { return $false }
                # And under another name, which a link can give it.
                if ($Token -and ([string]$_.diff).Contains($Token)) { return $false }
                if ($baselineMap.ContainsKey($p)) {
                    # (D142) Committed-range override: a path the task's commits
                    # contain is task work by definition — never baseline-excluded.
                    if ($committedRange -contains $p) { return $true }
                    $cur = ''
                    try {
                        $h = & git -C $ProjectDir hash-object $p 2>$null
                        if ($LASTEXITCODE -eq 0 -and $h) { $cur = ($h | Out-String).Trim() }
                    } catch { $cur = '' }
                    if ($cur -ne '' -and $cur -eq $baselineMap[$p]) { return $false }
                }
                return $true
            })
            if ($filtered.Count -ne $entries.Count) {
                # One entry at a time: -AsArray does not exist in Windows
                # PowerShell 5.1, where it threw and the unfiltered snapshot went out.
                $filteredJson = '[' + (@($filtered | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 10 -Compress }) -join ',') + ']'
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($filteredJson)
            }
        } catch {
            # Snapshot not parseable as the expected array — keep the raw bytes,
            # (D602) but never when they may hold the credentials file.
            $raw = [System.Text.Encoding]::UTF8.GetString($bytes)
            if ($raw -match '\.stride_auth\.md' -or ($Token -and $raw.Contains($Token))) { throw }
        }
        $b64 = [System.Convert]::ToBase64String($bytes)
        $body = @{ changed_files = @{ encoding = 'base64'; data = $b64 } } |
            ConvertTo-Json -Depth 5 -Compress
        $resp = Invoke-WebRequest `
            -Uri "$ApiBase/api/tasks/$TaskId/changed_files" `
            -Method Put `
            -Body $body `
            -ContentType 'application/json' `
            -Headers @{ Authorization = "Bearer $Token" } `
            -UseBasicParsing -TimeoutSec 30 -MaximumRedirection 0 -ErrorAction Stop
        $httpCode = "$([int]$resp.StatusCode)"
    } catch {
        # A non-2xx response throws a WebException carrying the real status
        # code — recover it so the self-heal records the true outcome. A
        # transport failure (no Response: connection refused, DNS, timeout)
        # stays '000', matching the bash twin's `|| printf '000'`.
        $_resp = $null
        try { $_resp = $_.Exception.Response } catch { $_resp = $null }
        if ($_resp -and $_resp.StatusCode) {
            $httpCode = "$([int]$_resp.StatusCode)"
        } else {
            $httpCode = '000'
        }
    }
    # Surface a failed upload instead of dropping it silently. The diff is
    # non-fatal to completion, so we warn rather than abort.
    if ($httpCode -notmatch '^2') {
        [Console]::Error.WriteLine(
            "stride-hook: changed_files upload failed (HTTP $httpCode) for task $TaskId")
    } else {
        # (W2994) A 2xx means the server holds the diff, so the local copy in
        # the working tree has done its job and is removed. Any other outcome
        # ('000', a refused upload, a non-2xx) keeps it for the retry.
        Remove-Item -LiteralPath $snapshotPath -Force -ErrorAction SilentlyContinue
    }
    return $httpCode
}

# Record the outcome of a changed_files PUT attempt (W1094) so the
# before_review self-heal can verify it on a fresh timeout budget. Task id
# and HTTP code ONLY — never the URL or bearer token (the file lives
# untracked in the project root alongside the other .stride artifacts).
function Write-DiffUploadState {
    param([string]$TaskId, [string]$HttpCode)
    # Best-effort: a failed state write must never block the hook.
    $null = Write-StrideStateFile -Dest (Join-Path $ProjectDir '.stride-diff-upload-state') `
        -Text "task_id=$TaskId`nhttp_code=$HttpCode`n"
}

# (D127) Resolve the authoritative task id for the CURRENT completion from the
# /complete or /mark_reviewed URL in the command, independent of the env cache.
# Mirror of stride-hook.sh's task_id_from_command. Those URLs always carry
# /api/tasks/<id>/<action>, so the changed_files upload targets the task the
# agent is actually completing even when a hidden claim left a STALE TASK_ID in
# the env cache — the confirmed empty-changed_files root cause (G321/D126: the
# diff was PUT to the previous task). Returns '' for the claim path (whose URL
# has no id); callers fall back to the env-cache TASK_ID then.
function Get-TaskIdFromCommand {
    param([string]$CommandText)
    if ($CommandText -match '/api/tasks/([0-9]+)/(?:complete|mark_reviewed)') {
        return $Matches[1]
    }
    return ''
}

# Fire-and-forget upload of the per-file diff snapshot to the Stride server.
# Mirror of stride-hook.sh's finalize_after_doing PUT path. The URL and token
# come from .stride_auth.md only (Read-HeartbeatAuth), never from the agent's
# command (D602). Silently no-ops if any prerequisite
# is missing (snapshot file, URL, token, TASK_ID) so behavior degrades to the
# legacy on-disk-only snapshot.
function Invoke-FinalizeAfterDoing {
    if ($HookName -ne 'after_doing') { return }
    $snapshotPath = Join-Path $ProjectDir '.stride-changed-files.json'

    # (D127) Target the task id from the /complete URL, not the env cache, so a
    # stale TASK_ID from a hidden claim response cannot route the diff to the
    # wrong task. Fall back to the env-cache TASK_ID only if the URL carries no id.
    # (W2994) Resolved BEFORE the snapshot check, because the no-review gate
    # needs it.
    $taskId = Get-TaskIdFromCommand -CommandText $Command
    if (-not $taskId) { $taskId = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process') }

    # (W2994, a port of stride W2993) A task that needs no review sends no
    # diff: no PUT and no upload-state record, and a snapshot already on disk
    # (from the bash twin or an earlier attempt) is removed, so nothing in the
    # working tree still holds this diff.
    if (Test-TaskSkipsDiffUpload -TaskId $taskId) {
        Remove-Item -LiteralPath $snapshotPath -Force -ErrorAction SilentlyContinue
        return
    }
    if (-not (Test-Path $snapshotPath)) { return }

    $auth = Read-HeartbeatAuth
    $apiBase = $auth.Url
    $token = $auth.Token
    if (-not $apiBase -or -not $token -or -not $taskId) { return }

    $httpCode = Invoke-ChangedFilesUpload -TaskId $taskId -ApiBase $apiBase -Token $token
    # (W1094) Record the outcome after EVERY PUT attempt so the before_review
    # self-heal can verify it on a fresh timeout budget. A skipped PUT (missing
    # preconditions) deliberately writes nothing: missing state means "no
    # healthy upload on record" and the retry re-checks the same preconditions.
    Write-DiffUploadState -TaskId $taskId -HttpCode $httpCode
}

# (D142) Rewrite TASK_BASE_REF — and re-record the dirty baseline — AFTER the
# ## before_doing section has run. Mirror of stride-hook.sh's
# finalize_before_doing: the section's `git pull` moves HEAD, so a base captured
# before it anchors the after_doing diff at the PRE-pull commit and the snapshot
# spans another clone's pulled work (the D132/W1678 incident). Called from the
# main flow right after Invoke-StrideSection returns for the before_doing route,
# regardless of the section's exit code (the claim already succeeded —
# PostToolUse cannot veto it). Skips silently when HEAD is unresolvable (not a
# git repo) — the pre-section strip already removed any inherited TASK_BASE_REF
# in that case. copilot's dirty baseline rides in the env cache as a base64
# TASK_DIRTY_BASELINE line (W1516), so it is recomputed and re-written here
# rather than the reference plugin's .stride-dirty-baseline file.
function Invoke-FinalizeBeforeDoing {
    if ($HookName -ne 'before_doing') { return }
    $baseRef = ''
    try {
        $rev = & git -C $ProjectDir rev-parse HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $rev) { $baseRef = ($rev | Out-String).Trim() }
    } catch {
        $baseRef = ''
    }
    if (-not $baseRef) { return }
    try {
        # TASK_BASE_REF_TRUSTED marks a base written by THIS post-before_doing
        # capture (the task branch point by construction) — the bash twin's
        # resolve_snapshot_base skips its branch-point rule for marked bases so
        # a workflow that pushes its own task commits before completing stays
        # safe.
        $preserved = @()
        if (Test-Path $EnvCache) {
            $preserved = @(Get-Content $EnvCache -Encoding UTF8 | Where-Object { $_ -notmatch '^TASK_BASE_REF=' -and $_ -notmatch '^TASK_BASE_REF_TRUSTED=' -and $_ -notmatch '^TASK_DIRTY_BASELINE=' })
        }
        # (W1516→D142) The dirty baseline moves with the base capture: post-pull
        # paths hashed against the post-pull tree, so the exclusion set and the
        # diff anchor can never disagree. Kept in copilot's base64 env-cache
        # transport (unchanged storage; only the compute point moved).
        $dirtyBaselineB64 = Get-DirtyBaseline -Dir $ProjectDir
        # (D494) Quoted like the bash twin's finalize_before_doing, so both
        # twins write the same cache; the loader unquotes them exactly.
        $newLines = $preserved + ("TASK_BASE_REF=" + (ConvertTo-ShSingleQuoted -Value "$baseRef")) + "TASK_BASE_REF_TRUSTED='1'" + ("TASK_DIRTY_BASELINE=" + (ConvertTo-ShSingleQuoted -Value "$dirtyBaselineB64"))
        $null = Write-StrideStateFile -Dest $EnvCache -Text (($newLines -join "`n") + "`n")
        [System.Environment]::SetEnvironmentVariable('TASK_BASE_REF', $baseRef, 'Process')
        [System.Environment]::SetEnvironmentVariable('TASK_BASE_REF_TRUSTED', '1', 'Process')
        [System.Environment]::SetEnvironmentVariable('TASK_DIRTY_BASELINE', $dirtyBaselineB64, 'Process')
    } catch {
        # Best-effort — a failed rewrite must never block the hook.
    }
}

# (W1094) Self-heal for the changed_files upload — mirror of stride-hook.sh's
# self_heal_changed_files_upload. The after_doing gate can burn the whole hook
# budget, killing the process before or during the snapshot PUT — or the PUT
# itself returned non-2xx. before_review (PostToolUse on the same completion
# curl) runs on a FRESH budget, so it verifies the recorded outcome and re-PUTs
# the on-disk snapshot when no healthy upload is on record for the current task.
# Best-effort: never throws, never changes the hook's exit semantics. Like the
# bash twin's before_review path the on-disk snapshot is the source of truth, so
# the retry re-uploads it as-is.
function Invoke-SelfHealChangedFilesUpload {
    if ($HookName -ne 'before_review') { return }
    $snapshotPath = Join-Path $ProjectDir '.stride-changed-files.json'
    if (-not (Test-Path $snapshotPath)) { return }
    # (D127) Prefer the task id from the /complete URL over the env-cache TASK_ID
    # so the self-heal re-PUTs to the CORRECT task even after a stale claim.
    $taskId = Get-TaskIdFromCommand -CommandText $Command
    if (-not $taskId) { $taskId = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process') }
    if (-not $taskId) { return }
    # (W2994) A no-review task never uploads, so there is nothing to heal.
    # Checked once the target task is known, so a flag that belongs to another
    # task never suppresses this one's heal.
    if (Test-TaskSkipsDiffUpload -TaskId $taskId) { return }

    # Healthy 2xx recorded for THIS task → do not re-upload (snapshot semantics
    # anchor at after_doing time; avoid pointless API load). Missing file,
    # different task id, or non-2xx/empty code → retry.
    $stateFile = Join-Path $ProjectDir '.stride-diff-upload-state'
    $stateTask = ''
    $stateCode = ''
    if (Test-Path $stateFile) {
        try {
            foreach ($line in Get-Content -Path $stateFile -Encoding UTF8) {
                if ($line -match '^task_id=(.*)$' -and -not $stateTask) { $stateTask = $Matches[1] }
                if ($line -match '^http_code=(.*)$' -and -not $stateCode) { $stateCode = $Matches[1] }
            }
        } catch {
            # Unreadable state degrades to "retry".
        }
    }
    if ($stateTask -eq $taskId -and $stateCode -match '^2') { return }

    $auth = Read-HeartbeatAuth
    $apiBase = $auth.Url
    $token = $auth.Token
    if (-not $apiBase -or -not $token) { return }

    $httpCode = Invoke-ChangedFilesUpload -TaskId $taskId -ApiBase $apiBase -Token $token
    Write-DiffUploadState -TaskId $taskId -HttpCode $httpCode
    # (W1658) before_review is the LAST retry. A non-2xx here means the diff is
    # definitively lost for this task — surface it loudly (distinct from the
    # per-attempt warning) and mark the state file unresolved so the failure is
    # actionable and never silently swallowed. A later successful PUT overwrites
    # the state file, clearing the mark. Non-blocking: the hook exit code is
    # unchanged and the completion still succeeds.
    if ($httpCode -notmatch '^2') {
        [Console]::Error.WriteLine("stride-hook: CHANGED_FILES UPLOAD UNRESOLVED for task $taskId (HTTP $httpCode) after the before_review retry — the review will show NO file diffs. Re-run the changed_files PUT to recover.")
        # Best-effort: a failed marker write must never block the hook.
        $null = Write-StrideStateFile -Dest (Join-Path $ProjectDir '.stride-diff-upload-state') -Text "unresolved=yes`n" -Append
    }
}

# Per-hook timeout budget in seconds (W1513), keyed on the section name. Mirror
# of stride-hook.sh:_hook_timeout_secs: after_doing = 120; before_doing /
# before_review / after_review / after_goal (and any unrecognized section) = 60.
# Every inner limit sits well under the 300s outer host budget in hooks.json. A
# positive-integer $env:STRIDE_HOOK_TIMEOUT_SECS overrides the budget for every
# section (used by the suites to exercise the timeout path without waiting out
# the real limits, and as an advanced-tuning knob); unset/non-numeric is ignored.
function Get-HookTimeoutSecs {
    param([string]$Section)
    $override = $env:STRIDE_HOOK_TIMEOUT_SECS
    if ($override -match '^[0-9]+$' -and [int]$override -gt 0) {
        return [int]$override
    }
    switch ($Section) {
        'after_doing' { return 120 }
        default       { return 60 }
    }
}

# True when a line ends with a shell line-continuation backslash (W1515).
# Mirror of stride-hook.sh:_has_line_continuation: a trailing backslash
# continues onto the next line only when unescaped — the run of trailing
# backslashes has ODD length. An even run is a literal backslash and does not
# continue. Trailing whitespace is significant (a backslash + space does not
# continue); leading whitespace was already trimmed by the caller.
function Test-LineContinuation {
    param([string]$Line)
    $n = 0
    $i = $Line.Length - 1
    while ($i -ge 0 -and $Line[$i] -eq '\') { $n++; $i-- }
    return (($n % 2) -eq 1)
}

# --- Parse and execute one .stride.md hook section ---
# Mirror of stride-hook.sh:run_stride_section. Takes a section name and:
#   1. Parses the first `## <section>` ```bash``` block from .stride.md.
#   2. Returns 0 immediately when the section is missing or the body is empty
#      (back-compat no-op).
#   3. Otherwise executes each command via `Start-Process bash -c …`; on first
#      failure emits structured failed-JSON and returns 2.
#   4. On all-success emits structured success-JSON and returns 0.
#
# CRITICAL: JSON is routed via [Console]::Out.WriteLine, not via the function
# output pipeline. PowerShell collects pipeline output as the function's
# return value, so `$obj | ConvertTo-Json` inside would pollute the caller's
# `$rc = Invoke-StrideSection ...` assignment with the JSON string alongside
# the int return, breaking the `-ne 0` gate.
function Invoke-StrideSection {
    param([string]$Section)

    $rawContent = Get-Content $StrideMd -Raw -Encoding UTF8
    $rawContent = $rawContent -replace "`r`n", "`n"
    $sectionLines = $rawContent -split "`n"

    $secCommands = ''
    $secFound = $false
    $secCapture = $false

    foreach ($rawLine in $sectionLines) {
        $line = $rawLine.TrimEnd("`r")

        if ($line -match '^## (.+)$') {
            if ($secFound) { break }
            $heading = $Matches[1].TrimEnd()
            if ($heading -eq $Section) { $secFound = $true }
            continue
        }

        if ($secFound) {
            if ($line -match '^```bash') {
                $secCapture = $true
                continue
            }
            if ($line -match '^```') {
                if ($secCapture) { break }
                continue
            }
            if ($secCapture) {
                $secCommands += $line + "`n"
            }
        }
    }

    if (-not $secCommands.Trim()) {
        Invoke-FinalizeAfterDoing
        return 0
    }

    # Build the command list, joining backslash line-continuations (W1515) so a
    # multi-line command runs as ONE command. Blank/comment skipping applies
    # only when starting a fresh command ($secPending empty); a line pulled in
    # by a continuation is appended verbatim. Non-continued input reduces to the
    # pre-W1515 behavior, so single-line commands parse identically.
    $secCmdList = @()
    $secPending = ''
    foreach ($cmd in ($secCommands -split "`n")) {
        $trimmedCmd = $cmd.TrimStart()
        if ($secPending -ne '') {
            $trimmedCmd = $secPending + $trimmedCmd
            $secPending = ''
        } else {
            if (-not $trimmedCmd) { continue }
            if ($trimmedCmd.StartsWith('#')) { continue }
        }
        if (Test-LineContinuation $trimmedCmd) {
            # Drop the single continuation backslash; hold the rest for the next
            # line (literal backslashes preceding it are preserved).
            $secPending = $trimmedCmd.Substring(0, $trimmedCmd.Length - 1)
            continue
        }
        $secCmdList += $trimmedCmd
    }
    # Flush a dangling continuation (final fenced line ended with a backslash).
    if ($secPending -ne '') { $secCmdList += $secPending }

    if ($secCmdList.Count -eq 0) {
        Invoke-FinalizeAfterDoing
        return 0
    }

    Set-Location $ProjectDir

    # Early per-file diff snapshot (W1093) — capture and upload BEFORE the gate
    # commands run, so a slow or failing after_doing gate can't kill the process
    # before the diff upload completes. Invoke-FinalizeAfterDoing gates
    # internally on the GLOBAL $HookName, so this is inert for after_goal (and
    # every non-after_doing hook). The post-loop call below stays as a refresh
    # that picks up any files the gate commands themselves changed.
    Invoke-FinalizeAfterDoing

    # (W3283, a port of stride W3280) Before the first command: report the hook
    # outcome as started, when this run reports at all. Foreground, bounded,
    # before the section budget starts, and never on this function's output.
    try { $null = Start-StrideHookOutcome -Section $Section } catch { }

    $secCompletedCmds = @()
    # Parallel to $secCompletedCmds: one object per successful command holding
    # its tail-truncated stdout/stderr, folded into the success JSON's
    # commands_output array (D65). Keeps passing-gate output off stderr so it is
    # not rendered under a false hook-error label.
    $secCmdOutputs = @()
    # $secStartTime (whole seconds) drives the W1513 per-hook timeout elapsed
    # math; $secStopwatch (W1514) drives the millisecond duration_ms reported in
    # the success JSON — independent clocks so timeout budgeting keeps its cheap
    # second granularity while telemetry gains real sub-second fidelity.
    $secStartTime = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $secStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    # Per-hook timeout budget (W1513): the whole section shares $secHookLimit
    # seconds; each command waits only for the time REMAINING so the section
    # total can never exceed the limit (nor the 300s host ceiling).
    $secHookLimit = Get-HookTimeoutSecs $Section
    $secCmdIndex = 0
    $secCmdTotal = $secCmdList.Count

    foreach ($execTrimmed in $secCmdList) {
        # (W3251, port of stride W3189) Between commands - never before the
        # first - heartbeat when one is due by the 60-second rule, as the bash
        # twin's run_stride_section does. It never reads stdin or prints, and
        # never changes the section's output or exit code.
        if ($secCmdIndex -gt 0) { try { $null = Invoke-StrideHeartbeat -Activity $Section } catch { } }
        $secStdoutFile = [System.IO.Path]::GetTempFileName()
        $secStderrFile = [System.IO.Path]::GetTempFileName()

        try {
            # ProcessStartInfo.ArgumentList passes each element as an exact
            # argv entry on every platform. Start-Process -ArgumentList must
            # NOT be used here: it joins the elements into a single string,
            # which .NET on Unix re-splits on whitespace, so a multi-word
            # command reaches bash -c mangled and its output is lost.
            $secPsi = [System.Diagnostics.ProcessStartInfo]::new()
            $secPsi.FileName = 'bash'
            $secPsi.ArgumentList.Add('-c')
            $secPsi.ArgumentList.Add($execTrimmed)
            $secPsi.RedirectStandardOutput = $true
            $secPsi.RedirectStandardError = $true
            $secPsi.UseShellExecute = $false
            $secPsi.WorkingDirectory = (Get-Location).Path
            $proc = [System.Diagnostics.Process]::Start($secPsi)
            # Drain both pipes concurrently: a synchronous ReadToEnd on stdout
            # would deadlock if the child fills the stderr pipe buffer (~64KB)
            # while its stdout is still open — gate commands like `mix compile`
            # can emit that much warning text.
            $secOutTask = $proc.StandardOutput.ReadToEndAsync()
            $secErrTask = $proc.StandardError.ReadToEndAsync()

            # Enforce the per-hook budget (W1513). Each command waits only for
            # the time REMAINING in the section budget. Unlike bash — which needs
            # an external timeout/gtimeout and degrades to no enforcement when
            # neither exists — .NET's WaitForExit(ms) is always available, so
            # PowerShell always enforces. On expiry the child (and its tree) is
            # killed and the command is treated as a genuine failure with exit
            # code 124, matching the bash twin and preserving the after_doing
            # exit-2 block (a timeout is a failure, not a silent pass).
            $secElapsed = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $secStartTime
            $secRemainingMs = [int]([math]::Max(1, ($secHookLimit - $secElapsed))) * 1000
            $secTimedOut = $false
            if ($proc.WaitForExit($secRemainingMs)) {
                # Second argless WaitForExit ensures the async stdout/stderr
                # reads are fully flushed before we read their .Result.
                $proc.WaitForExit()
            } else {
                $secTimedOut = $true
                try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
                try { $proc.WaitForExit() } catch { }
            }
            Set-Content -Path $secStdoutFile -Value $secOutTask.Result -Encoding UTF8 -NoNewline
            Set-Content -Path $secStderrFile -Value $secErrTask.Result -Encoding UTF8 -NoNewline
            # Make a budget timeout self-describing (mirror of the bash twin's
            # exit-124 annotation) so the failed-JSON and fd2 message name the
            # cause; the synthesized exit code stays 124 for the diagnostician.
            if ($secTimedOut) {
                Add-Content -Path $secStderrFile -Encoding UTF8 `
                    -Value "stride-hook: $Section hook command exceeded its ${secHookLimit}s per-hook timeout budget"
            }

            $secCmdCode = if ($secTimedOut) { 124 } else { $proc.ExitCode }
            if ($secCmdCode -eq 0) {
                $secCompletedCmds += $execTrimmed
                # Do NOT write the passing command's output to stderr (D65):
                # Claude Code renders any hook stderr under a red error label
                # even on exit 0. Capture a tail-truncated copy — same 50-line
                # cap as the failure path — into $secCmdOutputs, folded into the
                # success JSON's commands_output array so agents keep visibility.
                $secOkStdout = ''
                $secOkStderr = ''
                if (Test-Path $secStdoutFile) {
                    # @() guards against $null (empty file) under StrictMode.
                    $allLines = @(Get-Content $secStdoutFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secOkStdout = $allLines -join "`n"
                }
                if (Test-Path $secStderrFile) {
                    $allLines = @(Get-Content $secStderrFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secOkStderr = $allLines -join "`n"
                }
                $secCmdOutputs += [ordered]@{
                    command = $execTrimmed
                    stdout  = $secOkStdout
                    stderr  = $secOkStderr
                }
            } else {
                $secCmdExit = $secCmdCode
                $secCmdStdout = ''
                $secCmdStderr = ''
                if (Test-Path $secStdoutFile) {
                    # @() coerces $null (empty file) into an empty array so
                    # .Count is safe under Set-StrictMode -Version Latest.
                    $allLines = @(Get-Content $secStdoutFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secCmdStdout = $allLines -join "`n"
                }
                if (Test-Path $secStderrFile) {
                    $allLines = @(Get-Content $secStderrFile -Encoding UTF8)
                    if ($allLines.Count -gt 50) { $allLines = $allLines[-50..-1] }
                    $secCmdStderr = $allLines -join "`n"
                }
                Remove-Item -Force $secStdoutFile, $secStderrFile -ErrorAction SilentlyContinue

                $secRemainingCmds = @()
                if (($secCmdIndex + 1) -lt $secCmdTotal) {
                    $secRemainingCmds = $secCmdList[($secCmdIndex + 1)..($secCmdTotal - 1)]
                }

                # (W3283) The failed outcome goes out before this hook returns
                # its failure: the command line only, never its output.
                try {
                    $null = Complete-StrideHookOutcome -Section $Section -DurationMs ([int]$secStopwatch.Elapsed.TotalMilliseconds) `
                        -Failed -TimedOut ([bool]$secTimedOut) -Command $execTrimmed
                } catch { }

                $failureResult = [ordered]@{
                    hook              = $Section
                    status            = 'failed'
                    failed_command    = $execTrimmed
                    command_index     = $secCmdIndex
                    exit_code         = $secCmdExit
                    stdout            = $secCmdStdout
                    stderr            = $secCmdStderr
                    commands_completed = $secCompletedCmds
                    commands_remaining = $secRemainingCmds
                }
                [Console]::Out.WriteLine(($failureResult | ConvertTo-Json -Depth 5 -Compress))

                [Console]::Error.WriteLine("Stride $Section hook failed on command $($secCmdIndex + 1)/$($secCmdTotal): $execTrimmed")
                if ($secCmdStderr) { [Console]::Error.WriteLine($secCmdStderr) }

                return 2
            }
        } finally {
            Remove-Item -Force $secStdoutFile, $secStderrFile -ErrorAction SilentlyContinue
        }

        $secCmdIndex++
    }

    # Per-file diff snapshot refresh (early call added in W1093) — re-capture
    # after the gate commands succeeded so files they changed are included.
    # No-op outside after_doing (gates on the GLOBAL $HookName, so calling this
    # for "after_goal" does not retrigger).
    Invoke-FinalizeAfterDoing

    $secStopwatch.Stop()
    $secDurationMs = [int]$secStopwatch.Elapsed.TotalMilliseconds
    # (W3283) Every command passed: the finished outcome.
    try { $null = Complete-StrideHookOutcome -Section $Section -DurationMs $secDurationMs } catch { }

    $successResult = [ordered]@{
        hook               = $Section
        status             = 'success'
        commands_completed = $secCompletedCmds
        commands_output    = @($secCmdOutputs)
        duration_ms        = $secDurationMs
    }
    [Console]::Out.WriteLine(($successResult | ConvertTo-Json -Depth 5 -Compress))

    return 0
}

# (D118/W1609) The single shared response resolver. Source order:
#   1. the canonical response file (survives harness truncation) — D118
#   2. Shape 1 tool_response.stdout wrap (Copilot Bash tool) — a TRUNCATED stdout
#      fails to parse and MUST resolve to $null (not the wrapper) so the D119
#      fresh call fires, hence elseif never a fall-through to the raw-object shape
#   3. Shape 2 tool_response is itself a JSON-encoded string
#   4. Shape 3 raw API JSON object directly (other harnesses)
#   5. Shape 4 W1086 persisted-output file named by a "Full output saved to:
#      <path>" stdout notice, when stdout was too large to inline
# Returns the parsed payload object, or $null. Reused by Test-AfterGoalInResponse,
# Set-AfterGoalEnv (env forwarding), AND the after_goal routing so none of them
# can diverge. Mirrors stride-hook.sh:extract_response_payload.
function Get-ResponsePayload {
    param([string]$InputJson)

    # (D118) Fast path — prefer the untruncated canonical response file.
    $fromFile = Read-CanonicalResponse
    if ($null -ne $fromFile) { return $fromFile }

    if (-not $InputJson) { return $null }

    try {
        $parsed = $InputJson | ConvertFrom-Json
    } catch {
        return $null
    }

    if ($parsed.PSObject.Properties.Name -notcontains 'tool_response') { return $null }
    $resp = $parsed.tool_response
    if (-not $resp) { return $null }

    $payload = $null

    if ($resp -is [PSCustomObject] -and $resp.PSObject.Properties.Name -contains 'stdout') {
        # Shape 1: {"stdout":"<json>"} wrap. A truncated stdout fails to parse and
        # MUST resolve to $null so the D119 fresh call fires — hence elseif, never
        # a fall-through to the raw-object shape below.
        try { $payload = $resp.stdout | ConvertFrom-Json } catch { $payload = $null }
    } elseif ($resp -is [string]) {
        # Shape 2: tool_response is itself a JSON-encoded string.
        try { $payload = $resp | ConvertFrom-Json } catch { $payload = $null }
    } elseif ($resp -is [PSCustomObject]) {
        # Shape 3: raw API JSON object directly (other harnesses).
        $payload = $resp
    }

    # (W1086) Shape 4: persisted-output file fallback. When the response is
    # large, Copilot writes the tool output to a file and leaves only a
    # "Full output saved to: <path>" notice in stdout. Recover the API JSON by
    # reading that file — an existing regular file parsed with ConvertFrom-Json
    # only; never invoked, dot-sourced, or written.
    if ($null -eq $payload) {
        $notice = $null
        if ($resp -is [PSCustomObject] -and $resp.PSObject.Properties.Name -contains 'stdout') {
            $notice = [string]$resp.stdout
        } elseif ($resp -is [string]) {
            $notice = $resp
        }
        if ($notice -and ($notice -imatch 'saved to')) {
            $noticeLine = ($notice -split "`n" | Where-Object { $_ -imatch 'saved to' } | Select-Object -First 1)
            if ($noticeLine) {
                $persistPath = '/' + ($noticeLine -replace '^[^/]*/', '')
                $persistPath = ($persistPath.TrimEnd()) -replace '"$', ''
                if (Test-Path -LiteralPath $persistPath -PathType Leaf) {
                    try {
                        $payload = (Get-Content -LiteralPath $persistPath -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json)
                    } catch {
                        $payload = $null
                    }
                }
            }
        }
    }

    return $payload
}

# (W2147) Loop-state helpers — the PowerShell mirrors of loop_state_safe /
# loop_state_payload_ok / write_loop_state / record_loop_state_for_completion in
# stride-hook.sh. The two halves must produce a BYTE-IDENTICAL record for the
# same input, so every type rule below is fixed once and asserted on both sides:
# positional key order, a real JSON boolean for needs_review, a
# second-precision UTC completed_at, one shared charset gate, compact
# separators, and exactly one trailing LF.
#
# ONE DOCUMENTED DIVERGENCE, on the same axis as the reference's: stride-hook.sh
# may exec Windows PowerShell 5.1, whose .NET Framework has no
# File.Move(src, dst, overwrite), so `-Force` there is delete-then-move. "Never
# partial" holds on both hosts — a reader sees the complete old file or none —
# but "never absent" holds only on pwsh 7+ and the bash half. That degrades
# safely: the gate this file feeds reads an absent file as "no completion
# awaiting a claim", so the window costs a missed gate, never a false one.

# Keep response bodies, task free text and multi-line content out of the file:
# every string that reaches it must first match a conservative charset.
# -cmatch, not -match, so the charset is case-sensitive as written.
#
# This gate is NOT what keeps the Bearer token out — its character class capped
# at 64 is a strict SUPERSET of the token charset. What keeps the token out is
# the narrowness of the two reads (the top-level `.session_id` scalar and
# `.data.identifier`), neither of which carries the token that rides in
# `tool_input.command`. See the matching note on the bash twin's loop_state_safe.
#
# The bash twin ENUMERATES its character set instead of using the ranges
# `A-Za-z0-9`, because a bracket range in a `case` glob is collation-based and
# would accept a non-ASCII letter that these .NET ranges — which are strictly
# code-point based — refuse. The two gates are equivalent because of that, not
# in spite of it.
#
# \z, NOT $. In .NET, `$` matches at end-of-string OR immediately before a
# trailing newline, so `abc\n` would pass here and be recorded verbatim while
# the bash twin's `case` glob — which enumerates these same characters —
# refuses it and degrades it to
# "unknown" — a cross-half divergence in exactly the charset gate whose job is
# to be identical. `\z` matches only at the very end, so the halves agree.
function Test-LoopStateSafe {
    param([string]$Value)
    if (-not $Value) { return $false }
    if ($Value.Length -gt 64) { return $false }
    return ($Value -cmatch '\A[A-Za-z0-9_.:-]+\z')
}

# Strip trailing newlines BEFORE validating, because that is what the bash twin
# unavoidably does: it reads both values through `$( ... )`, and command
# substitution strips every trailing newline. Without this the halves diverge on
# exactly one input — a value ending in "`n" — with bash recording the stripped
# form and PowerShell refusing it as unsafe.
#
# LF ONLY, deliberately: `$( )` strips linefeeds and leaves a carriage return
# behind, which bash's charset glob then refuses. Stripping CRLF here would
# record "abc" for "abc`r`n" where bash records "unknown" — closing the LF
# divergence by opening a CR one. Interior newlines are NOT stripped and both
# halves still refuse them, which is the behaviour that matters: the charset
# gate keeps a response body or a token out either way.
function ConvertTo-LoopStateValue {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return ($Value -creplace '\n+\z', '')
}

# A payload describes a SUCCESSFUL completion only when it carries the two
# fields the state file is built from. Every non-success body the API emits
# lacks `data` entirely, so this is the discriminator between a 2xx and a 422.
# Every property read is guarded: Set-StrictMode -Version Latest makes reading
# an absent property a TERMINATING error, which would turn "record nothing" into
# "fail the completion".
function Test-LoopStatePayloadOk {
    param($Payload)
    if ($null -eq $Payload) { return $false }
    if ($Payload -isnot [PSCustomObject]) { return $false }
    if ($Payload.PSObject.Properties.Name -notcontains 'data') { return $false }
    $d = $Payload.data
    if ($null -eq $d -or $d -isnot [PSCustomObject]) { return $false }
    if ($d.PSObject.Properties.Name -notcontains 'identifier') { return $false }
    if ($d.PSObject.Properties.Name -notcontains 'needs_review') { return $false }
    if ($d.identifier -isnot [string] -or -not $d.identifier) { return $false }
    if ($d.needs_review -isnot [bool]) { return $false }
    return $true
}

# Atomic and never fatal: the temp is staged in the DESTINATION directory so the
# move is a rename, a failure leaves no temp behind, and nothing throws. $_tmp
# MUST be initialised before the try — under Set-StrictMode -Version Latest a
# catch that references an unassigned variable throws again inside the catch and
# breaks the never-fatal contract.
#
# WriteAllText, not Set-Content: Set-Content's Windows PowerShell 5.1 default is
# ANSI, and it appends the platform newline (CRLF on Windows). WriteAllText is
# UTF-8 without BOM on both hosts, and the explicit "`n" is the single trailing
# LF the bash twin's `printf '%s\n'` writes.
function Write-LoopState {
    param([string]$Json)
    # A move onto a DIRECTORY relocates the temp inside it instead of failing,
    # so the catch never runs: the record lands where no reader looks and the
    # temp survives indefinitely. Refuse any destination that exists and is not
    # a regular file, rather than assuming the move fails when it is unusable.
    if ((Test-Path -LiteralPath $LoopStateFile) -and
        -not (Test-Path -LiteralPath $LoopStateFile -PathType Leaf)) {
        [Console]::Error.WriteLine('stride-hook: loop-state path is not a regular file; not recording')
        return
    }
    $_tmp = $null
    try {
        $_dir = Get-StrideDir
        if (-not (Test-Path -LiteralPath $_dir)) {
            New-Item -ItemType Directory -Force -Path $_dir -ErrorAction Stop | Out-Null
        }
        $_tmp = Join-Path $_dir ("loop-state.{0}.tmp" -f ([System.IO.Path]::GetRandomFileName()))
        [System.IO.File]::WriteAllText($_tmp, $Json + "`n")
        Move-StrideStateFile -Tmp $_tmp -Dest $LoopStateFile
    } catch {
        # Swallowed — never fatal to the completion — but announced on stderr,
        # so a persistently unwritable .stride/ is visible rather than silent.
        [Console]::Error.WriteLine('stride-hook: could not write the loop state; continuing')
        if ($_tmp -and (Test-Path -LiteralPath $_tmp)) {
            Remove-Item -LiteralPath $_tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

# (W3263, a port of stride W3261) Records the env cache's task:claim pair in .stride/.heartbeat-completed
# once a completion has succeeded, so the cache kept for after_goal sends a
# session signal rather than a task heartbeat whose 409 would print the stop
# message. The next claim writes a new claim id, so the marker stops matching.
function Write-CompletedClaim {
    param($Payload)
    $c = Read-HeartbeatCache
    if ($c.TaskId -notmatch '^[0-9]{1,18}\z' -or $c.ClaimId -notmatch '^[0-9]{1,18}\z') { return }
    $id = ''
    try { $id = [string]$Payload.data.id } catch { $id = '' }
    if ($id -cne $c.TaskId) { return }
    $dir = Get-StrideDir
    $file = Join-Path $dir '.heartbeat-completed'
    $tmp = $file + '.' + [guid]::NewGuid().ToString('N')
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText($tmp, ($c.TaskId + ':' + $c.ClaimId + "`n"))
        Move-StrideStateFile -Tmp $tmp -Dest $file
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
    # (W3390) After the marker, so a waiting-signal worker still running is
    # stopped by its gate. No end is sent: completing the task ends the wait.
    $waitPair = $c.TaskId + '.' + $c.ClaimId
    try {
        Remove-StrideUserWaitRecords -Dir $dir -Prefix ('.user-wait.' + $waitPair + '.')
        Remove-StrideUserWaitRecords -Dir $dir -Prefix ('.turn-wait.' + $waitPair + '.')
        Remove-Item -Force -LiteralPath (Join-Path $dir ('.user-wait-on.' + $waitPair)) -ErrorAction SilentlyContinue
    } catch { }
}

# Self-gates on before_review — the hook that fires AFTER a /complete succeeds.
# Never writes to the stdout stream: this script emits exactly one JSON
# document, so any diagnostic would corrupt it.
#
# $InputJson, never $Input: inside a function $Input rebinds to that function's
# own pipeline enumerator, so the script-scope hook input is only reachable
# through the parameter.
function Write-LoopStateForCompletion {
    param([string]$InputJson)

    if ($HookName -cne 'before_review') { return }

    $src = $null
    $own = Get-OwnCallPayload -InputJson $InputJson
    if (Test-LoopStatePayloadOk -Payload $own) {
        $src = $own
    } else {
        # Tier 2 — the harness truncated a large SUCCESS, so this call's own
        # stdout will not parse. Fall back to the canonical snapshot, but only
        # when it demonstrably belongs to THIS completion: `hooks` is an array
        # (a claim carries singular `hook`) and its task id equals the id this
        # command routed on. Both guards must hold, or the staleness Tier 1
        # avoids walks back in through the fallback.
        #
        # Get-TaskIdFromCommand is this port's equivalent of the reference's
        # $StrideRoute.TaskId, and the canonical payload is resolved lazily HERE
        # — mirroring the bash half — so the file read never happens on the
        # Tier-1 hit path.
        $routeId = Get-TaskIdFromCommand -CommandText $Command
        if ($routeId) {
            $canon = Get-ResponsePayload -InputJson $InputJson
            if (Test-LoopStatePayloadOk -Payload $canon) {
                $hasHooksArray = ($canon.PSObject.Properties.Name -contains 'hooks') -and
                                 ($canon.hooks -is [System.Collections.IEnumerable]) -and
                                 ($canon.hooks -isnot [string])
                $idMatches = $false
                if ($canon.data.PSObject.Properties.Name -contains 'id') {
                    $idMatches = ([string]$canon.data.id -ceq $routeId)
                }
                if ($hasHooksArray -and $idMatches) { $src = $canon }
            }
        }
    }
    # (W3263, a port of stride W3261) A successful completion: this claim is no longer held.
    if ($null -ne $src) { try { Write-CompletedClaim -Payload $src } catch { } }
    if ($null -eq $src) {
        # A 422 legitimately records nothing, and announcing every failed
        # completion would be noise. An UNPARSABLE body is the different case:
        # the completion may well have succeeded server-side and the evidence
        # is simply lost, indistinguishable from "nothing to record" unless
        # said.
        #
        # Decided by an actual PARSE, never by `$null -eq $own`: that would be
        # true for four distinct reasons — no input, no tool_response, an empty
        # tool_response, an unrecognised shape — of which only one is a parse
        # failure, so an ABSENT body would be announced as one that failed to
        # parse. A body of `false` or `null` parses fine and stays quiet, which
        # is what the bash twin's `jq empty` also does.
        $rawOwn = Get-OwnCallRawBody -InputJson $InputJson
        if ($rawOwn) {
            $ownParsed = $true
            try { $null = $rawOwn | ConvertFrom-Json } catch { $ownParsed = $false }
            if (-not $ownParsed) {
                [Console]::Error.WriteLine('stride-hook: completion response was unparsable; no loop state recorded')
            }
        } else {
            # W2182 overturns the silence here, on the same reasoning as the
            # bash half: the 422 excuse does not cover an ABSENT body. A 422
            # arrives WITH a well-formed body that parses and correctly records
            # nothing. An absent body means the response never reached this hook
            # at all, so the completion may have landed server-side while no
            # loop state exists — and the Stop gate reads a missing file as
            # "nothing to gate on" and PERMITS. Byte-identical to the bash line.
            [Console]::Error.WriteLine('stride-hook: no completion response reached this hook; no loop state recorded, so the Stop gate cannot tell this task was completed')
        }
        return
    }

    $ident = ConvertTo-LoopStateValue -Value ([string]$src.data.identifier)
    # W2182: defensive, and announced rather than silent. Test-LoopStatePayloadOk
    # has already proven a non-empty string identifier, so reaching this means
    # the server broke its own contract — there is no operator action, only a
    # fact worth not swallowing. Byte-identical to the bash line.
    if (-not (Test-LoopStateSafe -Value $ident)) {
        [Console]::Error.WriteLine('stride-hook: the completion response carried an identifier this hook will not record; no loop state recorded')
        return
    }

    # The session id is the ONLY field read out of the hook input, which also
    # carries the Bearer token in tool_input.command — never widen this read.
    # Copilot does not supply a session id today (its documented hook payload
    # has no such field), so this ordinarily degrades to "unknown"; the
    # attempt-then-degrade chain is implemented identically on both halves so
    # the two stay byte-identical if it ever starts supplying one.
    $sid = ''
    try {
        $parsed = $InputJson | ConvertFrom-Json
        if ($parsed -and $parsed.PSObject.Properties.Name -contains 'session_id') {
            $sid = [string]$parsed.session_id
        }
    } catch { $sid = '' }
    if (-not $sid) { $sid = [string]$env:CLAUDE_SESSION_ID }
    $sid = ConvertTo-LoopStateValue -Value $sid
    if (-not (Test-LoopStateSafe -Value $sid)) { $sid = 'unknown' }

    # [ordered], not @{}: a plain hashtable is unordered and would silently
    # scramble the key order the bash twin fixes positionally. [bool] is what
    # makes ConvertTo-Json emit the literal `true` rather than the string
    # "True". InvariantCulture is a deliberate hardening OVER the reference,
    # which omits it: `:` is the culture-sensitive time-separator placeholder in
    # a .NET custom format string, so on a non-invariant host this would emit
    # 10.34.02 where bash emits 10:34:02 — a byte divergence the reference has
    # simply never been run into.
    # W2182: defensive, and announced rather than silent, in lockstep with the
    # bash half. Test-LoopStatePayloadOk has already proven a real boolean, so
    # reaching this means the server broke its own contract -- there is no
    # operator action, only a fact worth not swallowing. Byte-identical message.
    if ($src.data.needs_review -isnot [bool]) {
        [Console]::Error.WriteLine('stride-hook: the completion response carried a non-boolean needs_review; no loop state recorded')
        return
    }
    # (W3283, a port of stride W3280) A needs_review task waits in Review still
    # held, so its before_review section reports outcomes.
    if ([bool]$src.data.needs_review -and $src.data.PSObject.Properties.Name -contains 'id') {
        $script:StrideReviewHeldTid = [string]$src.data.id
    }

    $obj = [ordered]@{
        identifier   = $ident
        needs_review = [bool]$src.data.needs_review
        completed_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        session_id   = $sid
    }
    # W2182: the two assembly failures announce too. Returning in silence here
    # loses a completion that may well have landed, and leaves the Stop gate
    # reading a missing file as "nothing to gate on". Byte-identical messages.
    try {
        $json = $obj | ConvertTo-Json -Compress -Depth 4
    } catch {
        [Console]::Error.WriteLine('stride-hook: the loop-state record could not be assembled; no loop state recorded, so the Stop gate cannot tell this task was completed')
        return
    }
    if (-not $json) {
        [Console]::Error.WriteLine('stride-hook: the loop-state record came out empty; no loop state recorded, so the Stop gate cannot tell this task was completed')
        return
    }
    Write-LoopState -Json $json
}

# Pure predicate on an ALREADY-resolved payload object: does it carry an
# after_goal hook entry? Single-sourced so Test-AfterGoalInResponse and
# Invoke-AfterGoalRouting share one detection (mirrors bash payload_has_after_goal).
function Test-PayloadHasAfterGoal {
    param($Payload)

    if ($null -eq $Payload) { return $false }
    if (-not ($Payload.PSObject.Properties.Name -contains 'hooks')) { return $false }
    if ($null -eq $Payload.hooks) { return $false }

    foreach ($entry in @($Payload.hooks)) {
        if ($entry -and ($entry.PSObject.Properties.Name -contains 'name') -and $entry.name -eq 'after_goal') {
            return $true
        }
    }

    return $false
}

# Detect an `after_goal` entry in the response. (D118) The payload shapes and the
# canonical-file fast path live in Get-ResponsePayload now — detection and env
# extraction must agree. ConvertFrom-Json is always available in PowerShell so
# no $HAS_JQ-style gate is needed.
function Test-AfterGoalInResponse {
    param([string]$InputJson)

    Test-PayloadHasAfterGoal -Payload (Get-ResponsePayload -InputJson $InputJson)
}

# Export the server-supplied `env` object from an ALREADY-RESOLVED response
# payload's after_goal hook entry (W1512). Mirror of
# stride-hook.sh:export_after_goal_env. The stride-workflow SKILL promises
# GOAL_ID/GOAL_IDENTIFIER/GOAL_TITLE/GOAL_DESCRIPTION (plus BOARD_*/COLUMN_*/
# AGENT_NAME when present) reach the after_goal child process. This selects the
# FIRST after_goal hook entry's `env` object and sets each key VERBATIM into the
# process environment so the subsequent Invoke-StrideSection 'after_goal' (which
# runs the section via `bash -c`, inheriting the process env) sees them.
#
# (D119) Takes a resolved payload object — NOT a hook input — so the D118 fast
# path and the D119 fresh-call path can both feed Invoke-AfterGoalSection a
# payload they already resolved (the fast path via Get-ResponsePayload, the fresh
# call via the synthetic after_goal-entry wrapper it builds from the endpoint env).
#
# Contract: values are copied verbatim; NEVER invented, derived, or looked up
# client-side. A missing env object (or missing keys) is a clean no-op.
function Set-AfterGoalEnv {
    param($Payload)

    if ($null -eq $Payload) { return }
    if (-not ($Payload.PSObject.Properties.Name -contains 'hooks')) { return }
    if ($null -eq $Payload.hooks) { return }

    $agEntry = $null
    foreach ($entry in @($Payload.hooks)) {
        if ($entry -and ($entry.PSObject.Properties.Name -contains 'name') -and $entry.name -eq 'after_goal') {
            $agEntry = $entry
            break
        }
    }
    if ($null -eq $agEntry) { return }

    $agEnv = $null
    if ($agEntry.PSObject.Properties.Name -contains 'env') { $agEnv = $agEntry.env }

    if ($null -ne $agEnv -and ($agEnv -is [PSCustomObject])) {
        foreach ($prop in $agEnv.PSObject.Properties) {
            # (D494) A name the cache may not hold is never exported or written.
            if (-not (Test-EnvCacheKey -Key $prop.Name)) { continue }
            $val = if ($null -eq $prop.Value) { '' } else { [string]$prop.Value }
            [System.Environment]::SetEnvironmentVariable($prop.Name, $val, 'Process')
            # (W1612) Persist to the env cache so the agent's SEPARATE follow-up
            # PATCH /api/tasks/:goal_id/after_goal process (which does NOT inherit
            # this hook's process env) can read GOAL_* too.
            $null = Write-StrideStateFile -Append -Dest $EnvCache -Text (("{0}={1}" -f $prop.Name, (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value $val))) + "`n")
        }
    }

    # (W1612) Parent-id fallback: the server may build the after_goal env from
    # the completed child task and OMIT GOAL_ID (or send it empty). The parent
    # id in the same response's data object IS the goal id — without it the
    # ## after_goal section (and the follow-up PATCH) has no target.
    $goalId = [System.Environment]::GetEnvironmentVariable('GOAL_ID', 'Process')
    if (-not $goalId) {
        $parentId = $null
        $payloadProps = $Payload.PSObject.Properties.Name
        if (($payloadProps -contains 'data') -and $Payload.data -and
            ($Payload.data.PSObject.Properties.Name -contains 'parent_id')) {
            $parentId = $Payload.data.parent_id
        } elseif ($payloadProps -contains 'parent_id') {
            $parentId = $Payload.parent_id
        }
        if ($null -ne $parentId -and "$parentId") {
            [System.Environment]::SetEnvironmentVariable('GOAL_ID', "$parentId", 'Process')
            $null = Write-StrideStateFile -Append -Dest $EnvCache -Text (("GOAL_ID={0}" -f (ConvertTo-ShSingleQuoted -Value (ConvertTo-FlatEnvValue -Value "$parentId"))) + "`n")
        }
    }
}

# --- After-goal execution (shared by the D118 fast path and the D119 fresh call) ---
# (D119) Export GOAL_* from the given ALREADY-RESOLVED payload and run the local
# ## after_goal section as a blocking hook, restoring HOOK_NAME afterward.
# Centralised so both detection paths run the section identically — and, because
# Invoke-AfterGoalRouting calls exactly one path, exactly once (de-dup). Mirrors
# bash run_after_goal_section.
function Invoke-AfterGoalSection {
    param($Payload)
    Set-AfterGoalEnv -Payload $Payload
    $savedHookNameEnv = [System.Environment]::GetEnvironmentVariable('HOOK_NAME', 'Process')
    [System.Environment]::SetEnvironmentVariable('HOOK_NAME', 'after_goal', 'Process')
    $null = Invoke-StrideSection -Section 'after_goal'
    [System.Environment]::SetEnvironmentVariable('HOOK_NAME', $savedHookNameEnv, 'Process')
}

# (D119) Reliability guarantee. Detect after_goal via a fresh, hook-initiated
# GET /api/tasks/:id/after_goal_status (kanban W1613's compact endpoint). An HTTP
# call the hook makes itself is NOT subject to the Bash-tool output truncation
# that can gut the agent-handed /complete response, and needs zero agent
# cooperation. Runs ## after_goal from the endpoint's compact GOAL_* env when
# after_goal_armed is true. Best-effort: a missing prerequisite (TASK_ID/URL/
# token) or an unreachable / non-JSON endpoint degrades to a clean no-op — the
# server's grace-window worker still completes the goal. Never logs the token.
function Invoke-AfterGoalDetectionViaApi {
    $taskId = [System.Environment]::GetEnvironmentVariable('TASK_ID', 'Process')
    if (-not $taskId) { return }

    $auth = Read-HeartbeatAuth
    $apiBase = $auth.Url
    $token = $auth.Token
    if (-not $apiBase -or -not $token) { return }

    $resp = $null
    try {
        $resp = Invoke-WebRequest `
            -Uri "$apiBase/api/tasks/$taskId/after_goal_status" `
            -Method Get `
            -Headers @{ Authorization = "Bearer $token" } `
            -UseBasicParsing -TimeoutSec 10 -MaximumRedirection 0 -ErrorAction Stop
    } catch {
        return
    }
    if ($null -eq $resp) { return }

    $status = $null
    try { $status = $resp.Content | ConvertFrom-Json } catch { return }
    if ($null -eq $status) { return }

    $armed = $false
    if (($status.PSObject.Properties.Name -contains 'after_goal_armed') -and $status.after_goal_armed) {
        $armed = $true
    }
    if (-not $armed) { return }

    # Wrap the endpoint's flat env into the after_goal-hook-entry shape
    # Set-AfterGoalEnv consumes; carry goal_id as data.parent_id so a GOAL_ID
    # parent-id fallback still applies if the env omits it.
    $envObj = if ($status.PSObject.Properties.Name -contains 'env') { $status.env } else { [PSCustomObject]@{} }
    $goalId = if ($status.PSObject.Properties.Name -contains 'goal_id') { $status.goal_id } else { $null }
    $payload = [PSCustomObject]@{
        hooks = @([PSCustomObject]@{ name = 'after_goal'; env = $envObj })
        data  = [PSCustomObject]@{ parent_id = $goalId }
    }

    Invoke-AfterGoalSection -Payload $payload
}

# --- After-goal routing (W789 / D118 / D119) ---
# Two mutually-exclusive paths so ## after_goal runs at most once:
#   * Fast path (D118): a resolved (complete) payload answers definitively —
#     armed runs the section; parseable-but-absent means definitively not armed.
#   * Reliability guarantee (D119): a $null payload (truncated/absent/unparseable
#     handed response) triggers the hook-initiated fresh call.
function Invoke-AfterGoalRouting {
    param($Payload)

    if ($null -ne $Payload) {
        if (Test-PayloadHasAfterGoal -Payload $Payload) { Invoke-AfterGoalSection -Payload $Payload }
        return
    }

    Invoke-AfterGoalDetectionViaApi
}

# --- (W1094) Changed-files upload self-heal ---
# Runs only for before_review (gated internally). On a FRESH timeout budget it
# re-verifies the after_doing upload via .stride-diff-upload-state and re-PUTs
# the on-disk snapshot when no healthy 2xx is on record for this task. A
# successful after_doing upload short-circuits (no duplicate PUT). Best-effort:
# never blocks the primary hook.
Invoke-SelfHealChangedFilesUpload

# (W2147) Record the loop state for a successful completion. Self-gates on
# $HookName -ceq 'before_review' — the hook that fires after /complete succeeds
# — and is best-effort: a failure to record is announced on stderr and
# swallowed, never fatal to the completion. The try/catch is required because
# $ErrorActionPreference = 'Stop' makes any unguarded error terminating.
#
# Placed BEFORE Invoke-StrideSection, and that ordering is load-bearing rather
# than cosmetic: a failing `.stride.md` section body exits below with its own
# return code, which would otherwise suppress the record of a completion the
# SERVER ALREADY ACCEPTED. The record is evidence of the API completion, not of
# the local hook body.
try { Write-LoopStateForCompletion -InputJson $Input } catch { }

# (W3332, a port of stride W3273) A successful claim reports {step: claim,
# state: finished} in the background, before the section runs; only a claim
# whose own response proved the task identity and carried a claim id. Never
# fatal, never on stdout. The bash twin's call site, byte for byte.
if ($Phase -eq 'post' -and $HookName -eq 'before_doing' -and $script:TaskOwnerId -and $script:TaskClaimId) {
    try { Invoke-StrideStepClaim -TaskId $script:TaskOwnerId -ClaimId $script:TaskClaimId } catch { }
}

# (W3283) The bash twin's copilot_complete_route: Endpoint is `complete` for a
# completion command, and TaskId the task it names (the cached id for the
# documented $TASK_ID variable, a literal numeric segment as written, '' for
# anything else). Both are '' for every other command. Never throws.
function Get-CopilotCompleteRoute {
    param([string]$Cmd)
    $route = @{ Endpoint = ''; TaskId = '' }
    if ($Cmd -like '*/api/tasks/*/mark_reviewed*') { return $route }
    if ($Cmd -notlike '*/api/tasks/*/complete*') { return $route }
    $route.Endpoint = 'complete'
    if (-not (Test-Path -LiteralPath $EnvCache -PathType Leaf)) { return $route }
    $tid = (Read-HeartbeatCache).TaskId
    if ($tid -cnotmatch '^[0-9]+\z') { return $route }
    $seg = $Cmd.Substring($Cmd.IndexOf('/api/tasks/') + 11)
    $slash = $seg.IndexOf('/')
    if ($slash -ge 0) { $seg = $seg.Substring(0, $slash) }
    if (@('$TASK_ID', '${TASK_ID}', '"$TASK_ID"', '"${TASK_ID}"') -ccontains $seg) {
        $route.TaskId = $tid
    } elseif ($seg -cmatch '^[0-9]+\z') {
        $route.TaskId = $seg
    }
    return $route
}

# (W3283) The hook outcomes of this run need the task its completion command
# names; both fields stay empty for every other command.
try { $StrideRoute = Get-CopilotCompleteRoute -Cmd $Command } catch { $StrideRoute = $null }

# --- Execute the primary hook ---
# (D515) A claim that lost its id adds one fixed line for the agent. Stdout is
# one JSON document, so the line joins the section's, which prints straight to
# [Console]::Out and is held here for that. The host reads that JSON only when
# the hook exits 0, so a failed section also puts the line on stderr. It never
# changes the exit code.
if ($script:ClaimWarningDue) {
    $claimStdout = [Console]::Out
    $claimHeld = New-Object System.IO.StringWriter
    [Console]::SetOut($claimHeld)
    try { $primaryRc = Invoke-StrideSection -Section $HookName } finally { [Console]::SetOut($claimStdout) }
    [Console]::Out.Write((Add-ClaimWarningJson -SectionJson $claimHeld.ToString().Trim()) + "`n")
    if ($primaryRc -ne 0) { [Console]::Error.WriteLine('stride-hook: ' + $script:StrideClaimWarning) }
} else {
    $primaryRc = Invoke-StrideSection -Section $HookName
}

# (D142) Capture TASK_BASE_REF only now — AFTER ## before_doing ran its
# `git pull` / branch checkout — so the base is the post-pull branch point.
# Runs even when the section failed: the claim already succeeded (PostToolUse
# cannot veto it) and a partially-run section still leaves HEAD more accurate
# than the pre-pull value. No-op for every other hook route.
try { Invoke-FinalizeBeforeDoing } catch { }

# (W2526) Download the claimed task's attachments only NOW, after the
# ## before_doing section has finished and whatever it returned -- the twin of
# the bash half's call site, which explains why. Only a claim whose OWN
# response proved the task identity sets $script:AttachmentTaskText. Never
# fatal, and nothing reaches stdout.
if ($Phase -eq 'post' -and $HookName -eq 'before_doing' -and $script:AttachmentTaskText) {
    try { $null = Invoke-TaskAttachmentDownload -TaskText $script:AttachmentTaskText } catch { }
}

if ($primaryRc -ne 0) {
    exit $primaryRc
}

# (W3332) The bash twin's copilot_step_post_complete: the task id and outcomes
# file complete started is sent with, or $null when the command is not a
# completion. The URL segment is $TASK_ID (or ${TASK_ID}, either quoted), read
# from the env cache, or a literal number, which Invoke-StrideStepPost must
# then match to the cache; anything else sends nothing. The outcomes file is
# .stride/.outcomes-<stem>.json, the cached TASK_IDENTIFIER first when it is a
# 1-64 character [A-Za-z0-9_-] token, then the numeric id; a reparse point (a
# symlink) at .stride/ or the file is never read.
function Get-CopilotStepCompleteTarget {
    param([string]$Cmd)
    $tid = (Get-CopilotCompleteRoute -Cmd $Cmd).TaskId
    if (-not $tid) { return $null }
    $ident = [string]$env:TASK_IDENTIFIER
    if ($ident -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { $ident = '' }
    $file = ''
    $dir = Join-Path $ProjectDir '.stride'
    $di = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    if ($di -and $di.PSIsContainer -and -not ($di.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($stem in @($ident, $tid)) {
            if (-not $stem) { continue }
            $f = Join-Path $dir ('.outcomes-' + $stem + '.json')
            $fi = Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            if ($fi -and -not $fi.PSIsContainer -and -not ($fi.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $file = $f
                break
            }
        }
    }
    return @{ TaskId = $tid; File = $file }
}

# (W3332, a port of stride W3273) after_doing passed, so the completion goes
# out next: complete started and the skipped events, in the foreground, so they
# reach the server while the claim is still held.
if ($Phase -eq 'pre' -and $HookName -eq 'after_doing') {
    try {
        $stTarget = Get-CopilotStepCompleteTarget -Cmd $Command
        if ($stTarget) { Invoke-StrideStepComplete -TaskId $stTarget.TaskId -PayloadFile $stTarget.File }
    } catch { }
}

# --- After-goal routing (W789 / mirrors stride-hook.sh W504 / D118 / D119) ---
# When completing the last child of a goal, run the local `## after_goal`
# section as a blocking hook. Detection prefers the handed response when it is
# complete (D118 fast path via the file-first Get-ResponsePayload) and otherwise
# falls back to a fresh, hook-initiated GET /api/tasks/:id/after_goal_status that
# is immune to harness truncation (D119 — the reliability guarantee).
# Invoke-AfterGoalRouting keeps the two paths mutually exclusive so the section
# runs at most once. Missing `## after_goal` is a clean no-op; the server's
# grace-window worker still covers goal completion when neither path can detect
# it. A non-zero section exit is surfaced via the structured JSON shape (emitted
# by the function), never as a non-zero script exit (the primary curl succeeded).
if ($Phase -eq 'post' -and ($Command -match '/api/tasks/[^/]+/(complete|mark_reviewed)')) {
    Invoke-AfterGoalRouting -Payload (Get-ResponsePayload -InputJson $Input)
}

# Clean up per-lifecycle state after the final hook. after_goal piggy-backs on
# after_review when present, so this gate intentionally stays on $HookName ==
# 'after_review'. Mirrors stride-hook.sh, which removes both the env cache and
# the changed-files snapshot here.
if ($HookName -eq 'after_review') {
    Remove-Item -Force $EnvCache -ErrorAction SilentlyContinue
    Remove-Item -Force (Join-Path $ProjectDir '.stride-changed-files.json') -ErrorAction SilentlyContinue
    Remove-Item -Force (Join-Path $ProjectDir '.stride-diff-upload-state') -ErrorAction SilentlyContinue
}

exit 0
