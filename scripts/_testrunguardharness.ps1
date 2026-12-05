# Test-TestRunGuard.ps1 shared harness: the UTF-8 writer, the filename-safe
# runId helper, the per-case isolated hook copy + fake LOCALAPPDATA factory,
# the stdin-driven Fire process runner, and the output parsers (client-shape
# message extraction, single-JSON validation, replacement-line extraction).
# Dot-sourced by Test-TestRunGuard.ps1 into the caller's scope (uses its
# $Work / $Hook / $HookLib) - not a standalone suite.

# Filename-safe runId, matching Test-Run-Guard.ps1/Run-Tests-Guarded.ps1's
# Get-SafeRunId - the per-run suffix of every coordination file.
function Get-SafeRunId { param([string]$Id) $s = ([string]$Id).ToLowerInvariant() -replace '[^a-z0-9]', ''; if ($s -eq '') { $s = [guid]::NewGuid().ToString('N') } return $s }

# Per-case isolated hook copy + fake LOCALAPPDATA, so result/report/config state
# never collides across cases or with the real machine state.
# EVERY .ps1 beside the hook, not just the entry point. The real installer
# stages the whole hook PACKAGE, so a copy that took one file would exercise a
# runtime that cannot exist - and silently breaks the moment a hook grows a
# companion module, which Test-Run-Guard now has. One definition, so a future
# split cannot reintroduce the single-file copy at some other call site.
function Copy-HookPackage {
    param([Parameter(Mandatory = $true)][string]$Destination)
    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }
    foreach ($file in @(Get-ChildItem -LiteralPath (Split-Path -Parent $Hook) -File -Filter '*.ps1')) {
        Copy-Item $file.FullName (Join-Path $Destination $file.Name) -Force
    }
}

function New-IsolatedHookCopy {
    param([hashtable]$EnvOverrides = @{})
    $dir = Join-Path $Work ('hookcopy-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-HookPackage -Destination $dir
    Copy-TestRuntimeLibraries -SourceHookLib $HookLib -Destination (Join-Path $Work '_hooklib.ps1')
    # The shared tokenizer is a required sibling of _commandanalysis.ps1 since it
    # moved to hooks\_commandtokens.ps1; the repository layout keeps it one level up.
    Copy-Item (Join-Path (Split-Path -Parent $HookLib) '_commandtokens.ps1') (Join-Path $Work '_commandtokens.ps1') -Force
    if ($EnvOverrides.Count -gt 0) {
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($key in $EnvOverrides.Keys) { [void]$lines.Add($key + '=' + $EnvOverrides[$key]) }
        Write-Utf8 (Join-Path $dir '.env') (($lines.ToArray() -join "`r`n") + "`r`n")
    }
    $fakeLocal = Join-Path $dir '_fakelocal'
    New-Item -ItemType Directory -Path $fakeLocal -Force | Out-Null
    return [pscustomobject]@{ Script = (Join-Path $dir 'Test-Run-Guard.ps1'); LocalAppData = $fakeLocal }
}

# Older cases exercise downstream guards with an explicitly authorized fixture command.
function Add-GuardConsentFixture {
    param($Payload, [string]$LocalAppData, [string]$Client, [string]$Prompt, [string]$CurrentPrompt, [switch]$Assistant)
    & {
        . $HookLib
        $savedLocal = $env:LOCALAPPDATA; $savedClient = $env:HOOKMAKER_CLIENT
        try {
            $env:LOCALAPPDATA = $LocalAppData; $env:HOOKMAKER_CLIENT = $Client
            Register-UserTaskBoundary ([pscustomobject]@{ hook_event_name = 'UserPromptSubmit'; cwd = $Payload.cwd; session_id = $Payload.session_id; prompt = $CurrentPrompt; turn_id = $Payload['turn_id'] })
        }
        finally { $env:LOCALAPPDATA = $savedLocal; $env:HOOKMAKER_CLIENT = $savedClient }
    }
    $role = if ($Assistant) { 'assistant' } else { 'user' }
    $record = if ($Client -eq 'codex') {
        @{ type = 'event_msg'; payload = @{ type = $role + '_message'; message = $Prompt } }
    } else {
        @{ type = $role; sessionId = $Payload.session_id; cwd = $Payload.cwd; message = @{ role = $role; content = $Prompt } }
    }
    $Payload.transcript_path = Join-Path $Work ('consent-' + [guid]::NewGuid().ToString('N') + '.jsonl')
    Write-Utf8 $Payload.transcript_path (($record | ConvertTo-Json -Depth 6 -Compress) + "`n")
}

function Fire {
    param(
        [string]$HookPath, [string]$Cwd, [string]$EventName, [string]$Command,
        [string[]]$CommandArray, [string]$LocalAppData, [switch]$NoClaudeProjectDir, [string]$Exe = 'pwsh', [string]$SessionId = ([guid]::NewGuid().ToString('N')),
        [switch]$RequireConsent, [AllowEmptyString()][string]$ConsentPrompt, [string]$CurrentPrompt, [switch]$AssistantConsent
    )
    $toolInput = @{ description = 'x' }
    if ($PSBoundParameters.ContainsKey('CommandArray')) { $toolInput['command'] = @($CommandArray) }
    else { $toolInput['command'] = $Command }
    $obj = @{ session_id = $SessionId; cwd = $Cwd; hook_event_name = $EventName; tool_name = 'Bash'; tool_input = $toolInput }
    $client = if ($NoClaudeProjectDir) { 'codex' } else { 'claude' }
    if ($EventName -eq 'PreToolUse' -and (-not $RequireConsent -or $PSBoundParameters.ContainsKey('ConsentPrompt'))) {
        if (-not $PSBoundParameters.ContainsKey('ConsentPrompt')) { $ConsentPrompt = '::allow-local-ci "' + $Cwd + '" ci' }
        if (-not $PSBoundParameters.ContainsKey('CurrentPrompt')) { $CurrentPrompt = $ConsentPrompt }
        if ($client -eq 'codex') { $obj.turn_id = 'fixture-' + [guid]::NewGuid().ToString('N') }
        Add-GuardConsentFixture $obj $LocalAppData $client $ConsentPrompt $CurrentPrompt -Assistant:$AssistantConsent
    }
    $payload = $obj | ConvertTo-Json -Depth 6
    $token = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $inFile = Join-Path $Work ('in-' + $token + '.json')
    $outFile = Join-Path $Work ('out-' + $token + '.txt')
    $errFile = Join-Path $Work ('err-' + $token + '.txt')
    Write-Utf8 $inFile $payload
    if ($Exe -eq 'pwsh') { $file = (Get-Process -Id $PID).Path; $argLine = '-NoLogo -NoProfile -File "' + $HookPath + '"' }
    else { $file = 'powershell.exe'; $argLine = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $HookPath + '"' }
    $startArgs = @{
        FilePath               = $file; ArgumentList = $argLine; RedirectStandardInput = $inFile
        RedirectStandardOutput = $outFile; RedirectStandardError = $errFile
        NoNewWindow            = $true; PassThru = $true
    }
    if ((Get-Command Start-Process).Parameters.ContainsKey('Environment')) {
        # -Environment MERGES with the inherited environment, so an ambient
        # CLAUDE_PROJECT_DIR from this very runner would leak into a "Codex"
        # case. Set it explicitly to '' rather than omitting the key.
        $childEnv = @{ PATH = $env:PATH; LOCALAPPDATA = $LocalAppData }
        $childEnv['CLAUDE_PROJECT_DIR'] = if ($NoClaudeProjectDir) { '' } else { $Cwd }
        $childEnv['HOOKMAKER_CLIENT'] = $client
        $startArgs.Environment = $childEnv
    }
    $proc = Start-Process @startArgs
    # Bounded: -Wait has no ceiling. A hook that blocks on stdin or deadlocks
    # would otherwise hang this suite until the bucket's blunt per-suite limit
    # killed it, which reports a timed-out SUITE instead of this child.
    if (-not $proc.WaitForExit(180000)) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
        throw ('the hook child (pid ' + $proc.Id + ') did not exit within 180s and was terminated')
    }
    $out = if (Test-Path -LiteralPath $outFile) { ([System.IO.File]::ReadAllText($outFile)).Trim() } else { '' }
    $err = if (Test-Path -LiteralPath $errFile) { ([System.IO.File]::ReadAllText($errFile)).Trim() } else { '' }
    return [pscustomobject]@{ Exit = $proc.ExitCode; Out = $out; Err = $err }
}

# The model-visible text, whichever client shape carried it.
function Get-Message {
    param([string]$Out)
    if ([string]::IsNullOrWhiteSpace($Out)) { return '' }
    try { $parsed = $Out | ConvertFrom-Json } catch { return '' }
    foreach ($path in @('permissionDecisionReason', 'additionalContext')) {
        if ($null -ne $parsed.PSObject.Properties['hookSpecificOutput'] -and
            $null -ne $parsed.hookSpecificOutput.PSObject.Properties[$path]) {
            return [string]$parsed.hookSpecificOutput.$path
        }
    }
    if ($null -ne $parsed.PSObject.Properties['systemMessage']) { return [string]$parsed.systemMessage }
    return ''
}

function Test-IsSingleJson {
    param([string]$Out)
    if ([string]::IsNullOrWhiteSpace($Out)) { return $false }
    try { $null = $Out | ConvertFrom-Json; return $true } catch { return $false }
}

# Pulls the recommended invocation out of the finding: the line starting 'pwsh'.
function Get-Replacement {
    param([string]$Message)
    foreach ($line in ($Message -split "`n")) {
        if ($line.Trim() -match '^([A-Za-z_][A-Za-z0-9_]*=(''[^'']*''|\S+) )*pwsh ') { return $line.Trim() }
    }
    return ''
}
