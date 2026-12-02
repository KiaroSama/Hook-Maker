# Test-Run-Guard - the DURING stage of the three-stage test enforcement
# (global-test-rules.md "Three-Stage Test Enforcement", global-hook-rules.md
# "Test Hook Architecture").
#
# ROLE (global-hook-rules.md "Hook Roles"):
#   PreToolUse  -> GATE.     Refuses unbounded RAW test commands and supported
#                            literal guarded calls with invalid state binding
#                            BEFORE observation. Exact correction preserves
#                            caller options; never rewrites input or permissions.
#                            Foreign cwd and dynamic identity are not rebound.
#   PostToolUse -> DETECTOR. Reads the guarded runner's structured result and
#                            reports what actually happened - timeout, kill,
#                            leaked process, non-zero exit. Never blocks.
#
# WHY THE HOOK DOES NOT WATCH THE RUN: this process returns in milliseconds and
# is gone long before the suite finishes. The watchdog lives in
# scripts\Run-Tests-Guarded.ps1, which owns the child process for its whole
# life. This hook only decides whether that owner exists, and later reads what
# it recorded. "High CPU means hung" is a judgement neither of them makes -
# see the runner's Test-ShouldTerminate.
#
# RECOGNITION IS CONSERVATIVE AND STRUCTURED. The command is treated as DATA:
# tokenized with quotes respected, split on separator TOKENS, and matched on the
# PROGRAM token (plus, where it disambiguates, its subcommand). It is never
# evaluated, never concatenated into a shell string, and never handed to
# Invoke-Expression - this hook starts no process at all. A `pwsh -Command
# '<string>'` payload is deliberately NOT inspected: recognising it would mean
# parsing a shell, so it stays silent. Anything not positively recognised
# produces total silence; a false positive here would block real work.
#
# GUIDANCE ADDITIONS (E-04, output text only - the command guard itself is
# unchanged): a recognised raw test command's deny/advisory also states the
# deep-debug/test-policy bounds the replacement already enforces (bounded
# runner, documented native timeout where supported, wall/idle, one shared
# worker ceiling, tree cleanup, exit-code propagation, no ad hoc sleeps), and -
# only when the command VISIBLY writes textual output to a file - advises
# explicit UTF-8 output using official documented syntax only (PowerShell
# -Encoding utf8, Python PYTHONUTF8/PYTHONIOENCODING); it never invents an
# encoding flag, and file validation stays with Utf8-Encoding-Check.
#
# Optional .env next to this script (copy .env.example - it documents every key
# and the defaults). An invalid value is reported ONCE in plain text and the
# default is used: a malformed setting must never make this an unconditional
# blocker, nor silently disable it.
#
# COORDINATION STATE written for Test-Completion-Check. Project key =
# Get-ShortHash(lowercased cwd), the key Test-Temp-Cleanup and Cloudflare-Deploy
# already use. Every file is PER-RUN (keyed by <projectKey>-<runId>) so two
# concurrent guarded runs in one project never overwrite each other's evidence.
#   TestRunGuard-observed-<key>-<runId>.json  { observedUtc, projectFingerprint,
#       runId, commandFingerprint, guarded }
#       "a test command happened for THIS repo state". Written on PreToolUse for
#       every recognised test command - blocked, advised, or already guarded -
#       with `guarded` recording which. This is what lets Test-Completion-Check
#       refuse a "tests passed" claim when nothing produced a result. A blocked
#       command is recorded too: the intent to test is what creates the
#       obligation to show evidence, and the re-run through the guarded runner
#       (carrying the same -RunId this hook injected) writes the paired result.
#   TestRunGuard-result-<key>-<runId>.json    written by Run-Tests-Guarded.ps1
#       itself via the per-run -ResultPath this hook puts in the replacement.
#       PostToolUse enumerates the per-run files and pairs a result to the
#       observation by run identity.
#
# TestRunGuard-active-<key>-<runId>.json { ownerPid, ... } is NOT written by this
# hook, and that is deliberate - see the note above Write-ObservedRecord. Only
# Run-Tests-Guarded.ps1 knows its own live pid; its consumer treats an absent
# file as "not evaluated", so omitting it is silent, whereas a guessed pid would
# be a false completion blocker on a recycled process id.
#
# TIMESTAMPS ARE ISO-8601 ROUND-TRIP ('o'), never ticks. ConvertFrom-Json turns
# an 'o' string back into a Kind=Utc [DateTime], which the consumer's
# ConvertTo-UtcTime returns unchanged - no second offset subtraction, no drift.
# A ticks string is NOT parseable by [DateTime]::TryParse and would read as no
# timestamp at all (verified both ways on this machine).

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\_hooklib.ps1')

# ---- configuration ---------------------------------------------------------

$script:ConfigIssues = New-Object System.Collections.Generic.List[string]

# Values are never echoed back - a setting can hold anything a user typed.
# Only the KEY, the accepted range, and the default used instead are reported.
function Get-IntSetting {
    param([hashtable]$Config, [string]$Key, [int]$Default, [int]$Minimum, [int]$Maximum)
    if (-not $Config.ContainsKey($Key)) { return $Default }
    $raw = ([string]$Config[$Key]).Trim()
    if ($raw -eq '') { return $Default }
    $parsed = 0
    if (-not [int]::TryParse($raw, [ref]$parsed) -or $parsed -lt $Minimum -or $parsed -gt $Maximum) {
        [void]$script:ConfigIssues.Add($Key + ' integer ' + $Minimum + ' and ' + $Maximum + '; default=' + $Default)
        return $Default
    }
    return $parsed
}

function Get-BoolSetting {
    param([hashtable]$Config, [string]$Key, [bool]$Default)
    if (-not $Config.ContainsKey($Key)) { return $Default }
    $raw = ([string]$Config[$Key]).Trim().ToLowerInvariant()
    if ($raw -eq '') { return $Default }
    if ($raw -in @('1', 'true', 'yes', 'on')) { return $true }
    if ($raw -in @('0', 'false', 'no', 'off')) { return $false }
    [void]$script:ConfigIssues.Add($Key + ' 0/1; default=' + $(if ($Default) { '1' } else { '0' }))
    return $Default
}

function Get-ListSetting {
    param([hashtable]$Config, [string]$Key)
    if (-not $Config.ContainsKey($Key)) { return @() }
    return @(([string]$Config[$Key]).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}

# ---- command analysis and run identity ------------------------------------
# Loaded BEFORE _commandanalysis.ps1, which calls it. Optional like every
# sibling module: a runtime copied before this file existed must keep starting,
# and the fallback returns $false, which is exactly the old behaviour (nothing
# excluded) rather than a silently wider or narrower guard.
$ownScriptsPath = Join-Path $PSScriptRoot '_ownscripts.ps1'
if (Test-Path -LiteralPath $ownScriptsPath -PathType Leaf) { . $ownScriptsPath }
if ($null -eq (Get-Command -Name 'Test-IsOwnHookScript' -ErrorAction SilentlyContinue)) {
    function Test-IsOwnHookScript { param([string]$Path) return $false }
}
# Which spans of the command are DATA rather than instruction? Loaded BEFORE
# _commandanalysis.ps1 because it uses that file's program lists at CALL time,
# and optional like every sibling: the fallback returns the text untouched,
# which is exactly the old behaviour rather than a wider or narrower guard.
$dataBlocksPath = Join-Path $PSScriptRoot '_datablocks.ps1'
if (Test-Path -LiteralPath $dataBlocksPath -PathType Leaf) { . $dataBlocksPath }
if ($null -eq (Get-Command -Name 'Remove-InlineDataBlocks' -ErrorAction SilentlyContinue)) {
    function Remove-InlineDataBlocks { param([string]$Text) return $Text }
}
. (Join-Path $PSScriptRoot '_commandanalysis.ps1')
. (Join-Path $PSScriptRoot '_localbuildguard.ps1')
# Silent Execution (global-test-rules.md): would this INVOCATION open a window,
# whatever the runner does inside it? Optional, like every sibling module, so a
# runtime copied before it existed keeps the older behaviour rather than failing
# to start.
$script:VisibilityReady = $false
try {
    $visibilityPath = Join-Path $PSScriptRoot '_visibility.ps1'
    if (Test-Path -LiteralPath $visibilityPath -PathType Leaf) {
        . $visibilityPath
        $script:VisibilityReady = $true
    }
}
catch { $script:VisibilityReady = $false }
# Active-run correlation: whether a run that has no result yet is STILL GOING.
# Optional, like every other sibling module, so a runtime copied before it
# existed keeps the older behaviour (warn) instead of failing to start.
try {
    $activeOwnerPath = Join-Path $PSScriptRoot '_activeowner.ps1'
    if (Test-Path -LiteralPath $activeOwnerPath -PathType Leaf) { . $activeOwnerPath }
}
catch { }
try { $runnerStopPath = Join-Path $PSScriptRoot '_runnerstop.ps1'; if (Test-Path -LiteralPath $runnerStopPath -PathType Leaf) { . $runnerStopPath } } catch { }    # CI runner stops by name (optional sibling)

# ---- state -----------------------------------------------------------------

function Get-StateDirectory {
    $root = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($root)) { $root = [System.IO.Path]::GetTempPath() }
    return (Join-Path $root 'HookMaker\state')
}

# Reports the SAME finding only once. Without this the identical warning would
# be repeated on every event for an unchanged state.
function Test-ShouldReport {
    param([string]$StatePath, [string]$Fingerprint)
    try {
        if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
            if (([System.IO.File]::ReadAllText($StatePath)).Trim() -eq $Fingerprint) { return $false }
        }
    }
    catch { }
    try {
        $directory = Split-Path -Parent $StatePath
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($StatePath, $Fingerprint, (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { }
    return $true
}

. (Join-Path $PSScriptRoot '_observation.ps1')

# ---- per-run state file addressing ----------------------------------------
# Every coordination file is TestRunGuard-<kind>-<projectKey>-<runId>.json.
function Get-PerRunStatePath {
    param([string]$StateDirectory, [string]$Kind, [string]$ProjectKey, [string]$RunId)
    return (Join-Path $StateDirectory ('TestRunGuard-' + $Kind + '-' + $ProjectKey + '-' + (Get-SafeRunId $RunId) + '.json'))
}

# All per-run files for one kind, plus a legacy non-suffixed file if a run from an
# older build is still in flight. Each entry carries the parsed document and the
# file's age in minutes (age is by file write time - the same signal the single-
# file path used, so a test that back-dates a result still reads as stale).
function Get-PerRunStateEntries {
    param([string]$StateDirectory, [string]$Kind, [string]$ProjectKey)
    $entries = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($StateDirectory) -or -not (Test-Path -LiteralPath $StateDirectory -PathType Container)) { return @() }
    $files = New-Object System.Collections.Generic.List[object]
    try { foreach ($f in @(Get-ChildItem -LiteralPath $StateDirectory -Filter ('TestRunGuard-' + $Kind + '-' + $ProjectKey + '-*.json') -File -ErrorAction SilentlyContinue)) { [void]$files.Add($f) } } catch { }
    $legacy = Join-Path $StateDirectory ('TestRunGuard-' + $Kind + '-' + $ProjectKey + '.json')
    try { if (Test-Path -LiteralPath $legacy -PathType Leaf) { [void]$files.Add((Get-Item -LiteralPath $legacy -Force)) } } catch { }
    foreach ($file in $files) {
        $doc = $null
        try { $doc = Read-JsonFile $file.FullName } catch { $doc = $null }
        if ($null -eq $doc) { continue }
        $age = [double]::MaxValue
        try { $age = ([DateTime]::UtcNow - $file.LastWriteTimeUtc).TotalMinutes } catch { }
        [void]$entries.Add([pscustomobject]@{ Doc = $doc; Path = $file.FullName; AgeMinutes = $age })
    }
    return @($entries.ToArray())
}

# ---- output -----------------------------------------------------------------
# Client identity and wire shape now both live in Write-HookResult. The local
# Test-IsClaudeClient / Write-HookJson pair that used to serialise here is gone:
# it answered only "is it Claude", so every shape decision had to be re-derived
# at each call site instead of once in the output adapter.

# A real gate decision. Claude gets the documented permissionDecision; Codex
# does not document one for PreToolUse, so it gets the documented systemMessage
# plus exit 2, which feeds stderr back as a blocking error.
# A real gate decision, now through the shared adapter's 'deny' kind.
#
# 'deny' is NOT 'block' renamed. A PreToolUse permission decision is its own
# documented mechanism - Claude answers with permissionDecision, Codex has none
# and refuses by exiting 2 with the reason on stderr - so emitting decision:block
# here would not refuse a Claude tool call at all. The adapter reproduces both
# clients' bytes exactly, including the second top-level systemMessage key and
# Codex's exit 2.
function Write-Deny {
    param([string]$Message,[string]$Condition='advisory')
    $langInput = Get-Variable -Name hookInput -Scope Script -ValueOnly -ErrorAction SilentlyContinue; if ($null -ne $langInput -and (Get-Command Get-ReplyLanguageLine -ErrorAction SilentlyContinue)) { $Message += (Get-ReplyLanguageLine -HookInput $langInput -Prefix "`n") }; exit (Write-HookResult -EventName 'PreToolUse' -Kind 'deny' -Reason $Message -Condition $Condition).ExitCode
}

function Write-Advisory {
    param([string]$EventName, [string]$Message)
    # PreToolUse advisories are CONTEXT ONLY. permissionDecision "allow" is an
    # approval on Claude Code and Codex alike - it would skip the user's own
    # permission prompt - so an advisory never carries a decision at all.
    if ($EventName -eq 'PreToolUse') {
        exit (Write-HookResult -EventName $EventName -Kind 'advisory' -Message $Message).ExitCode
    }
    # Everywhere else this is a plain non-blocking notice, so it takes the
    # ordinary context shape. Codex moves from systemMessage to
    # hookSpecificOutput.additionalContext here: systemMessage is what Codex
    # documents for Stop, and this fires on PostToolUse. Claude also loses a
    # duplicate systemMessage key that carried the same text the model already
    # receives through additionalContext.
    exit (Write-HookResult -EventName $EventName -Kind 'advisory' -Message $Message).ExitCode
}

# ---- event -----------------------------------------------------------------

$hookInput = Read-HookInput
if ($null -eq $hookInput) { exit 0 }
$eventName = [string](Get-Field $hookInput 'hook_event_name')
if ($eventName -ne 'PreToolUse' -and $eventName -ne 'PostToolUse') { exit 0 }

# The command, as data. Claude sends a string; a Codex-style shell tool may send
# an argv ARRAY, which is already tokenized and needs no parsing at all.
$toolInput = Get-Field $hookInput 'tool_input'
$rawCommand = Get-Field $toolInput 'command'
if ($null -eq $rawCommand) { $rawCommand = Get-Field $toolInput 'cmd' }
if ($null -eq $rawCommand) { exit 0 }

$tokens = @()
if ($rawCommand -is [string]) {
    if ([string]::IsNullOrWhiteSpace($rawCommand)) { exit 0 }
    # The ONE place raw command text becomes tokens, so this is the one place
    # the data spans have to go. Everything downstream - segmentation,
    # recognition, the fingerprint and the suggested replacement - then sees
    # the same cleaned text, which is what keeps prose out of a replacement
    # command without a second guard for it.
    $tokens = @(Split-CommandTokens -Text (Remove-InlineDataBlocks -Text ([string]$rawCommand)))
}
elseif ($rawCommand -is [System.Collections.IEnumerable]) {
    $tokens = @(@($rawCommand) | ForEach-Object { [string]$_ } | Where-Object { $_ -ne '' })
}
if ($tokens.Count -eq 0) { exit 0 }

$projectRoot = [string](Get-Field $hookInput 'cwd')
if ([string]::IsNullOrWhiteSpace($projectRoot)) { $projectRoot = [string]$env:CLAUDE_PROJECT_DIR }
if ([string]::IsNullOrWhiteSpace($projectRoot)) { $projectRoot = (Get-Location).Path }

$config = Read-HookEnv (Join-Path $PSScriptRoot '.env')
$wallSeconds = Get-IntSetting $config 'TEST_GUARD_WALL_TIMEOUT_SECONDS' 1800 1 86400
$idleSeconds = Get-IntSetting $config 'TEST_GUARD_IDLE_TIMEOUT_SECONDS' 300 0 86400
$heartbeatSeconds = Get-IntSetting $config 'TEST_GUARD_HEARTBEAT_SECONDS' 10 1 3600
$maxMemoryMB = Get-IntSetting $config 'TEST_GUARD_MAX_MEMORY_MB' 0 0 1048576
$maxWorkers = Get-IntSetting $config 'TEST_GUARD_MAX_WORKERS' 0 0 1024
# A fixed literal delay at or above this many seconds in a DIRECT tool command is
# treated as a blind wait (0 disables the check). Short backoffs stay below it.
$maxBlindSleepSeconds = Get-IntSetting $config 'TEST_GUARD_MAX_BLIND_SLEEP_SECONDS' 30 0 86400
$advisoryOnly = Get-BoolSetting $config 'TEST_GUARD_ADVISORY_ONLY' $false
$localApproved = Get-BoolSetting $config 'ALLOW_LOCAL_HEAVY_BUILD' $false
$headedApproved = Get-BoolSetting $config 'ALLOW_AGENT_DESKTOP_HEADED' $false
$extraFragments = @(Get-ListSetting $config 'TEST_GUARD_EXTRA_TEST_COMMANDS')
$neverGuard = @(Get-ListSetting $config 'TEST_GUARD_NEVER_GUARD')

$stateDirectory = Get-StateDirectory
# Normalize-Path FIRST, then hash - the same pair Test-Completion-Check uses to
# READ these files back. It lowercased the raw cwd instead, so producer and
# consumer only agreed when the incoming cwd happened to already be canonical:
# a trailing separator, a '.' segment or a '..' round trip each produced a
# DIFFERENT key, and the observed records then sat under a key the completion
# gate never looks at. The gate could not be closed by running any number of
# tests, because the evidence was filed under another name. Reported from real
# use, on a machine whose state directory is shared across many projects.
#
# The codebase already warned about exactly this, in Get-RuntimeMetadataProjectKey:
# "Do not simplify it to GetFullPath or a bare ToLowerInvariant: neither trims a
# trailing separator, and that mismatch is a defect this project has already
# shipped once." This line was the bare-ToLowerInvariant half of that warning.
$projectKey = Get-ShortHash (Normalize-Path $projectRoot).ToLowerInvariant()
# result/observed are now PER-RUN (TestRunGuard-<kind>-<key>-<runId>.json) so two
# runs in one project never overwrite each other. The exact per-run path is built
# where the runId is known (PreToolUse) or discovered by enumeration (PostToolUse).
$reportStatePath = Join-Path $stateDirectory ('TestRunGuard-report-' + $projectKey + '.txt')
$configStatePath = Join-Path $stateDirectory ('TestRunGuard-config-' + $projectKey + '.txt')

# Invalid settings are reported once, then the defaults are used. Never a block:
# a typo in .env must not stop the agent from running anything.
$configNote = ''
if ($script:ConfigIssues.Count -gt 0) {
    $issues = 'Guard config: ' + (@($script:ConfigIssues.ToArray()) -join '; ') + '.'
    if (Test-ShouldReport -StatePath $configStatePath -Fingerprint (Get-ShortHash $issues)) { $configNote = ' ' + $issues }
}

$verdict = Get-CommandVerdict -Tokens $tokens -ExtraFragments $extraFragments -NeverGuard $neverGuard

# ---- PreToolUse: the gate --------------------------------------------------

if ($eventName -eq 'PreToolUse') {
    $localBuild = Get-LocalHeavyBuildFinding -Tokens $tokens -ProjectRoot $projectRoot -Approved:$localApproved -HeadedApproved:$headedApproved
    if ($null -ne $localBuild -and -not $localBuild.AllowBypass) {
        Write-Deny -Message ($localBuild.Reason + $configNote) -Condition $localBuild.Kind
    }
    # HM-06: a DIRECT ad hoc blind wait is caught before ordinary test guidance - it is not a
    # test command, it is a timing anti-pattern in the tool command itself. On a
    # confirmed finding the command is DENIED with an exact safe pattern (a
    # deadline-bounded readiness check), or advised-not-blocked under
    # TEST_GUARD_ADVISORY_ONLY. Both emitters exit; nothing here re-parses a shell.
    $blindWait = Get-BlindWaitFinding -Tokens $tokens -MaxBlindSleepSeconds $maxBlindSleepSeconds
    if ($null -ne $blindWait) {
        $blindMsg = '' + $blindWait.Reason + '. ' + $blindWait.SafePattern + $configNote
        if (@($tokens | Where-Object { (Get-ProgramName $_) -eq 'gh' }).Count -gt 0) { $blindMsg += ' For CI: silent background wait with installed jq (G:\Program Files\jq\jq.exe, jq-1.8.2) + gh --jq.' }
        if ($advisoryOnly) { Write-Advisory -EventName 'PreToolUse' -Message ('ADVISORY ONLY (TEST_GUARD_ADVISORY_ONLY=1) - ' + $blindMsg) }
        Write-Deny -Message $blindMsg
    }
    if ($null -ne $localBuild) {
        $buildMsg = 'LOCAL HEAVY BUILD: ' + $localBuild.CommandSummary + '. ' + $localBuild.Reason + $configNote
        if ($advisoryOnly) { Write-Advisory -EventName 'PreToolUse' -Message ('ADVISORY ONLY (TEST_GUARD_ADVISORY_ONLY=1) - ' + $buildMsg) }
        Write-Deny -Message $buildMsg -Condition 'required-workflow'
    }
    $runnerStop = if (Get-Command -Name 'Get-RunnerStopFinding' -ErrorAction SilentlyContinue) { Get-RunnerStopFinding -Tokens $tokens -ProjectRoot $projectRoot } else { $null }
    if ($null -ne $runnerStop) { if ($runnerStop.Deny -and -not $advisoryOnly) { Write-Deny -Message ($runnerStop.Message + $configNote) -Condition 'data-loss' }; Write-Advisory -EventName 'PreToolUse' -Message ($runnerStop.Message + $configNote) }

    # SILENT EXECUTION. Only a RECOGNISED test command is this hook's business,
    # and only an unmistakably visible form is refused - an ambiguous one emits
    # nothing and is never rewritten, exactly like every other uncertain case
    # here. A guarded command counts too: wrapping Run-Tests-Guarded.ps1 in a
    # detached Start-Process puts a window on the screen no matter what the
    # runner sets internally.
    if ($script:VisibilityReady) {
        $visible = Get-VisibleInvocationFinding -Tokens $tokens
        # A LAUNCHER HIDES THE TEST. `wt pwsh -File Run-Tests.ps1` has `wt` in
        # the program position, so ordinary recognition returns nothing and the
        # verdict is 'none' - on exactly the commands this check exists for.
        # So when the finding reports what it was launching, recognition is run
        # again on THAT. `Start-Process notepad.exe` strips to `notepad.exe`,
        # which is not a test command, and stays untouched.
        $launchesTest = ($verdict.Kind -ne 'none')
        if ($null -ne $visible -and -not $launchesTest -and $null -ne $visible.InnerTokens -and @($visible.InnerTokens).Count -gt 0) {
            $launchesTest = ($null -ne (Get-RecognizedTestCommand -Tokens @($visible.InnerTokens) -ExtraFragments $extraFragments))
        }
        if ($null -ne $visible -and $launchesTest) {
            $visibleMsg = '' + $visible.Reason + '. All task processes hidden. ' + $visible.SafeForm + $configNote
            if ($advisoryOnly) { Write-Advisory -EventName 'PreToolUse' -Message ('ADVISORY ONLY (TEST_GUARD_ADVISORY_ONLY=1) - ' + $visibleMsg) }
            Write-Deny -Message $visibleMsg
        }
    }

    if ($verdict.Kind -eq 'none') { if ($configNote -ne '') { Write-Advisory -EventName 'PreToolUse' -Message $configNote.Trim() }; exit 0 }
    $repositoryState = Get-RepositoryStateEvidence -ProjectRoot $projectRoot
    if ($repositoryState.State -eq 'unavailable') {
        $message = 'Test-Run-Guard: repository UNKNOWN; diagnosis=' + $repositoryState.Diagnosis + '; key=' + $projectKey + '. Authorized read/retry only; no identity/ACL/owner edits.'
        if ($advisoryOnly) { Write-Advisory -EventName PreToolUse -Message $message }
        Write-Deny -Message $message
    }
    $stateFingerprint = $repositoryState.BindingFingerprint
    # Every recognised test command is handed to Test-Completion-Check, whether
    # it is about to run guarded, run unguarded, or be blocked here. Silent -
    # this is a state handoff, not a finding. The observed record carries the run
    # identity so the consumer can bind a later result to THIS observation.
    $resultPath = ''
    if ($verdict.Kind -eq 'raw') {
        # A fresh, hook-controlled runId: it is injected into the replacement, so
        # only the result of THAT exact run can match. Both the observed record and
        # the -ResultPath handed to the runner are keyed by it, so concurrent runs
        # in one project never collide.
        $runId = [guid]::NewGuid().ToString('N')
        $observedPath = Get-PerRunStatePath -StateDirectory $stateDirectory -Kind 'observed' -ProjectKey $projectKey -RunId $runId
        $resultPath = Get-PerRunStatePath -StateDirectory $stateDirectory -Kind 'result' -ProjectKey $projectKey -RunId $runId
        $commandFp = Get-CommandFingerprint -ExecutablePath $verdict.Command.FilePath -ArgumentList $verdict.Command.Arguments
        Write-ObservedRecord -Path $observedPath -ProjectRoot $projectRoot -Guarded $false `
            -RunId $runId -RunIdControlled $true -CommandFingerprint $commandFp -ProjectFingerprint $stateFingerprint
    }
    elseif ($verdict.Kind -eq 'guarded') {
        # Reject invalid literal binding before writing; never substitute identity
        # only in observation. No literal RunId retains command+project+time fallback.
        $identity = Get-GuardedInvocationIdentity -Tokens $tokens -RawCommand $rawCommand
        $binding = Get-GuardedBindingFinding $identity $rawCommand $projectRoot $stateFingerprint
        if ($null -ne $binding) {
            if ($binding.Kind -eq 'unknown' -or $advisoryOnly) { Write-Advisory -EventName 'PreToolUse' -Message ($binding.Message + $configNote) }
            Write-Deny -Message ($binding.Message + $configNote)
        }
        $runIdControlled = -not [string]::IsNullOrWhiteSpace($identity.RunId)
        $runId = if ($runIdControlled) { $identity.RunId } else { [guid]::NewGuid().ToString('N') }
        $observedPath = Get-PerRunStatePath -StateDirectory $stateDirectory -Kind 'observed' -ProjectKey $projectKey -RunId $runId
        Write-ObservedRecord -Path $observedPath -ProjectRoot $projectRoot -Guarded $true `
            -RunId $runId -RunIdControlled $runIdControlled -CommandFingerprint $identity.CommandFingerprint -ProjectFingerprint $identity.ProjectFingerprint
    }
    if ($verdict.Kind -ne 'raw') {
        # Already bounded: never wrapped a second time. (Unrelated commands left above.)
        if ($configNote -ne '') { Write-Advisory -EventName 'PreToolUse' -Message $configNote.Trim() }
        exit 0
    }

    $runnerPath = Find-GuardedRunner -ProjectRoot $projectRoot
    if ($runnerPath -eq '') {
        Write-Advisory -EventName 'PreToolUse' -Message (
            'test (' + $verdict.Command.Label +
            ') unbounded; scripts\Run-Tests-Guarded.ps1 absent from ' +
            $projectRoot + '; need wall+' +
            'timeout, an idle/no-progress timeout and process-tree cleanup.' + $configNote)
    }

    $replacement = New-GuardedInvocation -RunnerPath $runnerPath -FilePath $verdict.Command.FilePath `
        -Arguments $verdict.Command.Arguments -WallSeconds $wallSeconds -IdleSeconds $idleSeconds `
        -HeartbeatSeconds $heartbeatSeconds -MaxMemoryMB $maxMemoryMB -MaxWorkers $maxWorkers -ResultPath $resultPath `
        -RunId $runId -ProjectFingerprint $stateFingerprint -AssignmentPrefix @(Get-Field $verdict.Command 'Assignments')

    # The cap now travels with the replacement: -MaxWorkers reaches the runner,
    # which exports the resolved ceiling as HOOKMAKER_MAX_TEST_WORKERS so an
    # env-aware runner (this repo's scripts\Run-Tests.ps1) clamps itself to it.
    # We do NOT rewrite the recognised command's own worker flag: every framework
    # spells it differently (pytest -n, jest --maxWorkers, vitest --maxThreads,
    # go -p, cargo -j, dotnet -m, -ThrottleLimit) and the command that actually
    # oversubscribes usually carries no worker flag at all - it auto-detects. So
    # for a framework that does NOT read the variable this stays advice; the note
    # tells the model to pass that framework's own flag.
    $workerNote = ''
    if ($maxWorkers -gt 0) {
        $workerNote = ' Workers=' + $maxWorkers + ' (HOOKMAKER_MAX_TEST_WORKERS); pass flag <=' + $maxWorkers + '.'
    }

    # E-04: one concise line naming the deep-debug/test-policy requirements the
    # replacement already enforces, so the model can verify instead of re-derive.
    # Guidance only - the command guard above is unchanged.
    $ddNote = ' CI first: exact pushed-SHA result; local light/blocked fallback only.' +
    ' Bounds: wall+idle, shared workers, tree cleanup, no blind sleeps, native timeout.' +
    ' Final CI after edits; global-test-rules.md FULL, no detached owner.'

    # E-04: maintained-textual-output advisory. Fires ONLY when the raw command
    # VISIBLY writes output to a file (a standalone top-level '>'/'>>' token with
    # a non-null target, or an Out-File/Set-Content/Tee-Object/tee token). The
    # advice names ONLY official documented syntax (PowerShell -Encoding utf8;
    # Python's PYTHONUTF8/PYTHONIOENCODING env vars) and never invents an
    # encoding flag for an arbitrary tool - file validation itself belongs to
    # Utf8-Encoding-Check, not this hook.
    $utf8Note = ''
    for ($ti = 0; $ti -lt $tokens.Count; $ti++) {
        $tok = [string]$tokens[$ti]
        $tokLower = $tok.ToLowerInvariant()
        $isFileRedirect = $false
        if (($tok -eq '>' -or $tok -eq '>>') -and $ti + 1 -lt $tokens.Count) {
            $target = ([string]$tokens[$ti + 1]).ToLowerInvariant()
            if ($target -ne '$null' -and $target -ne 'nul' -and $target -ne '/dev/null') { $isFileRedirect = $true }
        }
        elseif ($tokLower -in @('out-file', 'set-content', 'tee-object', 'tee')) { $isFileRedirect = $true }
        if ($isFileRedirect) {
            $utf8Note = ' Text UTF-8: documented -Encoding utf8/PYTHONUTF8=1/PYTHONIOENCODING=utf-8; Utf8-Encoding-Check validates.'
            break
        }
    }

    $message = 'Test-Run-Guard: advisory, ' + $verdict.Command.Label + ' unowned/unbounded:' + "`n" + $replacement + "`n" + 'Exit 124=timeout; PostToolUse reads -ResultPath.' + $workerNote + $ddNote + $utf8Note + $configNote

    if ($advisoryOnly) {
        # TEST_GUARD_ADVISORY_ONLY=1: the finding still goes out, the command
        # still runs.
        Write-Advisory -EventName 'PreToolUse' -Message ('ADVISORY ONLY (TEST_GUARD_ADVISORY_ONLY=1) - ' + $message)
    }
    Write-Deny -Message $message
}

# ---- PostToolUse: the detector ---------------------------------------------

if ($verdict.Kind -eq 'none') {
    if ($configNote -ne '') { Write-Advisory -EventName 'PostToolUse' -Message $configNote.Trim() }
    exit 0
}

# Discover THIS run's result among the PER-RUN files. What ran is what we see: a
# guarded invocation carries its runId (and inner command fingerprint); a raw
# command carries neither, so we bind through the observed record written for it
# at PreToolUse. Identity FIRST, age only after - a result whose runId/command/
# project fingerprint does not match the observation, or which started before it,
# is from a DIFFERENT run and is not evidence, however fresh its file is.
$stateFingerprint = Get-StateFingerprintFor -ProjectRoot $projectRoot
$thisRunId = ''
$thisCommandFp = ''
$identityUnresolved = $false
if ($verdict.Kind -eq 'guarded') {
    $identity = Get-GuardedInvocationIdentity -Tokens $tokens -RawCommand $rawCommand
    $thisRunId = [string]$identity.RunId
    $thisCommandFp = [string]$identity.CommandFingerprint
    $identityUnresolved = ([string]::IsNullOrWhiteSpace($thisCommandFp) -or $null -ne (Get-GuardedBindingFinding $identity $rawCommand $projectRoot $stateFingerprint))
}
elseif ($verdict.Kind -eq 'raw') {
    $thisCommandFp = Get-CommandFingerprint -ExecutablePath $verdict.Command.FilePath -ArgumentList $verdict.Command.Arguments
}

$observedEntries = Get-PerRunStateEntries -StateDirectory $stateDirectory -Kind 'observed' -ProjectKey $projectKey
$resultEntries = Get-PerRunStateEntries -StateDirectory $stateDirectory -Kind 'result' -ProjectKey $projectKey

# The observed record for THIS run: an exact runId match (guarded with -RunId)
# first, else the newest current-state observation whose command matches.
$observed = $null
if ($thisRunId -ne '') {
    $byRun = @($observedEntries | Where-Object { [string](Get-Field $_.Doc 'runId') -eq $thisRunId })
    if ($byRun.Count -gt 0) { $observed = $byRun[0].Doc }
}
if ($null -eq $observed -and $thisCommandFp -ne '') {
    $byCmd = @($observedEntries | Where-Object {
            if (([string](Get-Field $_.Doc 'commandFingerprint')) -ne $thisCommandFp) { return $false }
            $oFp = [string](Get-Field $_.Doc 'projectFingerprint')
            if ([string]::IsNullOrWhiteSpace($oFp)) { $oFp = [string](Get-Field $_.Doc 'fingerprint') }
            return ($oFp -eq $stateFingerprint)
        } | Sort-Object { [string](Get-Field $_.Doc 'observedUtc') } -Descending)
    if ($byCmd.Count -gt 0) { $observed = $byCmd[0].Doc }
}

# The result: the one that matches the observation by identity; if none matches
# but a result exists for the SAME command, keep it so we can say DIFFERENT run
# rather than pretend nothing ran; with no observation at all fall back to the
# newest result (a legacy/unrecognised flow).
$result = $null
$resultAgeMinutes = [double]::MaxValue
if ($null -ne $observed) {
    $paired = @($resultEntries | Where-Object { Test-ResultMatchesObserved -Result $_.Doc -Observed $observed -CurrentStateFingerprint $stateFingerprint } | Sort-Object AgeMinutes)
    if ($paired.Count -gt 0) { $result = $paired[0].Doc; $resultAgeMinutes = $paired[0].AgeMinutes }
    elseif ($thisCommandFp -ne '') {
        $sameCmd = @($resultEntries | Where-Object { ([string](Get-Field $_.Doc 'commandFingerprint')) -eq $thisCommandFp } | Sort-Object AgeMinutes)
        if ($sameCmd.Count -gt 0) { $result = $sameCmd[0].Doc; $resultAgeMinutes = $sameCmd[0].AgeMinutes }
    }
}
else {
    $newest = @($resultEntries | Sort-Object AgeMinutes)
    if ($newest.Count -gt 0) { $result = $newest[0].Doc; $resultAgeMinutes = $newest[0].AgeMinutes }
}

$identityMatches = $true
if ($null -ne $observed) {
    $identityMatches = (Test-ResultMatchesObserved -Result $result -Observed $observed -CurrentStateFingerprint $stateFingerprint)
}
$isStale = ($identityUnresolved -or $null -eq $result -or -not $identityMatches -or $resultAgeMinutes -gt 60)

# STILL EXECUTING IS NOT MISSING EVIDENCE. On a client whose shell call returns
# before the child does, the result document legitimately does not exist yet at
# PostToolUse. Accusing that run of leaving no evidence is wrong and teaches the
# reader to ignore the message that matters. Deferral is granted ONLY on an
# owned active marker that matches this run/command/repository and whose
# recorded owner is provably the process running right now; anything weaker
# stays unknown and keeps the warning below. Defer never means passed.
if ($isStale -and $null -eq $result) {
    $activeEntries = Get-PerRunStateEntries -StateDirectory $stateDirectory -Kind 'active' -ProjectKey $projectKey
    $stillRunning = Get-DeferringActiveRun -ActiveEntries $activeEntries -RunId $thisRunId -CommandFingerprint $thisCommandFp -StateFingerprint $stateFingerprint -Observed $observed
    if ($null -ne $stillRunning) {
        $deferMessage = 'STILL EXECUTING; verified live owner PID=' + [string](Get-Field $stillRunning 'ownerPid') +
        '; receipt pending, no outcome evidence. ' +
        'Await exit/read receipt before outcome claim.' + $configNote
        if (Test-ShouldReport -StatePath $reportStatePath -Fingerprint (Get-ShortHash ('active|' + [string](Get-Field $stillRunning 'runId')))) {
            Write-Advisory -EventName 'PostToolUse' -Message $deferMessage
        }
        exit 0
    }
}

if ($isStale) {
    # NEVER claims the run was fine. It says exactly what is missing.
    $reason = if ($identityUnresolved) { 'argv/exe UNKNOWN' }
    elseif ($null -eq $result) { 'guarded receipt absent' }
    elseif (-not $identityMatches) { 'receipt run/command/state differs; outcome UNPROVEN' }
    else { 'stale receipt (' + [Math]::Round($resultAgeMinutes) + 'm old)' }
    $message = 'Test-Run-Guard: ' + $reason + '. Outcome UNPROVEN, no pass claim. Rerun scripts\Run-Tests-Guarded.ps1.' + $configNote
    if (Test-ShouldReport -StatePath $reportStatePath -Fingerprint (Get-ShortHash ('stale|' + $verdict.Kind + '|' + [string]$identityUnresolved + '|' + [string]$identityMatches + '|' + [Math]::Round($resultAgeMinutes / 10)))) {
        Write-Advisory -EventName 'PostToolUse' -Message $message
    }
    exit 0
}

$overall = [string](Get-Field $result 'overall')
$exitCode = Get-Field $result 'exitCode'
$terminateReason = [string](Get-Field $result 'terminateReason')
$terminateDetail = [string](Get-Field $result 'terminateDetail')
$lastProgress = [string](Get-Field $result 'lastProgress')
$leaked = @(Get-Field $result 'leakedProcessIds')
$elapsed = Get-Field $result 'elapsedSeconds'
$peakMemory = Get-Field $result 'peakMemoryMB'
$peakTree = Get-Field $result 'peakTreeSize'
$startedUtc = [string](Get-Field $result 'startedUtc')

$findings = New-Object System.Collections.Generic.List[string]

if ($overall -eq 'terminated') {
    $detail = if ($terminateDetail -ne '') { $terminateDetail } else { 'no detail' }
    [void]$findings.Add('TERMINATED after ' + $elapsed + 's; reason: ' +
        $(if ($terminateReason -ne '') { $terminateReason } else { 'unknown' }) + ' (' + $detail + '). ' +
        'termination != test assertion failure.')
    # The single most useful field when asking "where was it when it died".
    if ($lastProgress -ne '') { [void]$findings.Add('Last progress: ' + $lastProgress) }
    else { [void]$findings.Add('No progress.') }
}
elseif ($null -ne $exitCode -and [int]$exitCode -ne 0) {
    [void]$findings.Add('Exit=' + [int]$exitCode + '; ' + $elapsed + 's; did NOT pass.')
    if ($lastProgress -ne '') { [void]$findings.Add('Last output: ' + $lastProgress) }
}

if (@($leaked).Count -gt 0) {
    [void]$findings.Add('PROCESS LEAK: ' + (@($leaked) -join ', ') + ' survived. Verify/reap.')
}

if ($findings.Count -eq 0) { exit 0 }    # clean run - stay silent

$context = @()
if ($null -ne $peakMemory -and [double]$peakMemory -gt 0) { $context += ('peak memory ' + $peakMemory + 'MB') }
if ($null -ne $peakTree -and [int]$peakTree -gt 0) { $context += ('peak process tree ' + $peakTree) }
$contextLine = ''
if ($context.Count -gt 0) { $contextLine = ' Resource use: ' + ($context -join ', ') + '.' }

$message = 'Guard result: ' + (@($findings.ToArray()) -join ' ') + $contextLine + $configNote

# Bound to THIS run: a new run (new startedUtc) or a changed outcome reports
# again; the same unchanged result never does.
$fingerprint = Get-ShortHash ($startedUtc + '|' + $overall + '|' + [string]$exitCode + '|' + $terminateReason + '|' + (@($leaked) -join ','))
if (-not (Test-ShouldReport -StatePath $reportStatePath -Fingerprint $fingerprint)) { exit 0 }

Write-Advisory -EventName 'PostToolUse' -Message $message
