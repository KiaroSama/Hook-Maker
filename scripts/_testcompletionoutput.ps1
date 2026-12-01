# Test-TestCompletionCheck.ps1 scenario block: OUTPUT SHAPE - both client
# shapes and the Codex block-vs-advisory distinction, TEST_COMPLETION_
# ADVISORY_ONLY, .env validation reported once and never widening what is
# blocked on, exactly one valid JSON document on stdout, and the Windows
# PowerShell 5.1 host.
#
# Dot-sourced by Test-TestCompletionCheck.ps1 into the caller's scope (uses
# its harness, helpers and workspace) - not a standalone suite.

    & {
        . (Join-Path $HooksRoot 'Test-Completion-Check/_output.ps1')
        foreach ($line in @('DEEP DEBUG: COMPLETE', '# **DEEP DEBUG: COMPLETE**', 'FINAL CLOSURE: BLOCKED', '# **FINAL CLOSURE: BLOCKED**')) {
            Check ('verdict parser accepts ' + $line) (Test-WorkflowVerdictLine $line)
        }
        foreach ($line in @((([string][char]0x200F) + '# **DEEP DEBUG: COMPLETE**'), ('# **FINAL CLOSURE: BLOCKED**' + [char]0x2069), 'DEEP DEBUG: COMPLETE pending', '# **not a verdict**')) {
            Check 'verdict parser rejects bidi marks and lookalike prose' (-not (Test-WorkflowVerdictLine $line))
        }
        $runtimeInput = [pscustomobject]@{ cwd = $Work; session_id = 'verdict-adapter'; hook_event_name = 'Stop' }
        $savedLocal = $env:LOCALAPPDATA
        $capture = New-Object IO.StringWriter
        $stdout = [Console]::Out
        try {
            $env:LOCALAPPDATA = $Work
            [Console]::SetOut($capture)
            $null = Write-HookResult -Client claude -EventName Stop -Kind advisory -HookName 'Test-Completion-Check' -HookInput $runtimeInput `
                -Message "Ordinary`n`nblocked`n`n`n# **DEEP DEBUG: BLOCKED**`n`n`nReason`n`n`n# **FINAL CLOSURE: BLOCKED**`n`n`nReason"
        }
        finally { [Console]::SetOut($stdout); $env:LOCALAPPDATA = $savedLocal }
        Check 'adapter keeps both headings and their blank lines while rewriting ordinary prose' (
            (ConvertFrom-HookOutput $capture.ToString()).systemMessage -match 'Ordinary\nunverified\n{3}# \*\*DEEP DEBUG: BLOCKED\*\*\n{3}Reason\n{3}# \*\*FINAL CLOSURE: BLOCKED\*\*\n{3}Reason') $capture.ToString()
    }

    # =====================================================================
    # R035: a LIVE guarded run is the safety condition, so it is what a real gate
    # is proved with here. A terminated receipt is reported, never stopped on.
    Write-Host '--- both client shapes, and the Codex block-vs-advisory distinction ---' -ForegroundColor Cyan
    $c = New-IsolatedHookCopy
    $p = New-GitRepo 'Shapes'
    Write-ActiveMarker -Copy $c -Root $p -ProcessId $PID
    $r = Fire -Copy $c -Cwd $p
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'Claude: a real gate emits decision:block' (
        $null -ne $doc -and $doc.decision -eq 'block' -and $null -eq $doc.PSObject.Properties['hookSpecificOutput']) $r.Out
    $c2 = New-IsolatedHookCopy
    Write-ActiveMarker -Copy $c2 -Root $p -ProcessId $PID
    $r = Fire -Copy $c2 -Cwd $p -Codex
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'Codex: a real gate also emits decision:block (forcing continuation is the point of a gate)' (
        $null -ne $doc -and $doc.decision -eq 'block') $r.Out
    Check 'Codex: a real gate does NOT use the advisory systemMessage shape' (
        $null -ne $doc -and $null -eq $doc.PSObject.Properties['systemMessage']) $r.Out

    # Raw evidence, not changing diagnostic/task wording, owns failed delivery.
    foreach($hostName in @('pwsh','powershell.exe')){
        foreach($clientName in @('claude','codex')){
            $c=New-IsolatedHookCopy
            $p=New-GitRepo ('Repeat-'+$hostName+'-'+$clientName)
            Write-GuardedResult $c $p -Overall failed -ExitCode 1 -AgeMinutes 2880
            $receipt=Get-RunStateFile $c $p result
            $legacy=Read-JsonFile $receipt;$legacy.projectFingerprint=''
            Write-Utf8 $receipt ($legacy|ConvertTo-Json -Depth 8)
            $hash=(Get-FileHash $receipt).Hash
            $first=Fire $c $p -Exe $hostName -Codex:($clientName-eq'codex') -SessionId 'repeat'
            Check ('completed failure first blocks '+$hostName+' '+$clientName) ((Get-BlockReason $first.Out)-ne'') ($first.Out+$first.Err)
            $again=Fire $c $p -Exe $hostName -Codex:($clientName-eq'codex') -SessionId 'repeat' -Prompt 'different task diagnostic'
            # R035 FR-003/AC-05: an unchanged finding is reported ONCE per
            # fingerprint - the repeat is silent, not repeated and definitely
            # not a continuation. Silence here is the contract, so the check is
            # that nothing was emitted at all, not that a second copy arrived.
            Check ('completed failure repeat never continues and never repeats '+$hostName+' '+$clientName) ($again.Exit-eq0-and$again.Out-eq'') ($again.Out+$again.Err)
            $state=Get-CompletionStateDoc $c $p
            Check 'delivery is neither recovery nor disposition' ((Get-ResolvedCount $state)-eq0-and@(Get-Field $state 'recoveryAssociations').Count-eq0-and@(Get-Field $state 'historicalDispositions').Count-eq0-and(Get-FileHash $receipt).Hash-ceq$hash)
        }
    }

    # ---- advisory-only: the same finding must never become a Codex block ----
    $c = New-IsolatedHookCopy @{ TEST_COMPLETION_ADVISORY_ONLY = '1' }
    $p = New-GitRepo 'Advisory'
    Write-GuardedResult -Copy $c -Root $p -Overall 'terminated' -ExitCode 124 -TerminateReason 'wallTimeout' -TerminateDetail 'exceeded the 1800s wall ceiling'
    $r = Fire -Copy $c -Cwd $p
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'ADVISORY_ONLY on Claude: reported through non-continuing systemMessage, never blocked' (
        $r.Exit -eq 0 -and $null -ne $doc -and $null -eq $doc.PSObject.Properties['decision'] -and
        $doc.systemMessage -match 'wallTimeout') $r.Out
    Check 'ADVISORY_ONLY on Claude: the advisory does not inject hookSpecificOutput' (
        $null -ne $doc -and $null -eq $doc.PSObject.Properties['hookSpecificOutput']) $r.Out
    $c2 = New-IsolatedHookCopy @{ TEST_COMPLETION_ADVISORY_ONLY = '1' }
    Write-GuardedResult -Copy $c2 -Root $p -Overall 'terminated' -ExitCode 124 -TerminateReason 'wallTimeout' -TerminateDetail 'x'
    $r = Fire -Copy $c2 -Cwd $p -Codex
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'ADVISORY_ONLY on Codex: systemMessage only - NEVER decision:block (no forced-continuation loop)' (
        $r.Exit -eq 0 -and $null -ne $doc -and $null -eq $doc.PSObject.Properties['decision'] -and
        [string]$doc.systemMessage -match 'wallTimeout') $r.Out
    Check 'ADVISORY_ONLY on Codex: no Claude-only field is invented' (
        $null -ne $doc -and $null -eq $doc.PSObject.Properties['hookSpecificOutput'])
    $r = Fire -Copy $c2 -Cwd $p -EventName 'SubagentStop' -Codex
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'SubagentStop advisory keeps the same non-blocking Codex shape' (
        $null -ne $doc -and $null -eq $doc.PSObject.Properties['decision']) $r.Out

    # =====================================================================
    Write-Host '--- .env validation: reported once, and never widens what is blocked on ---' -ForegroundColor Cyan
    $c = New-IsolatedHookCopy @{ TEST_COMPLETION_EVIDENCE_MINUTES = 'not-a-number' }
    $p = New-GitRepo 'BadEvidence'
    Write-GuardedResult -Copy $c -Root $p -Overall 'terminated' -ExitCode 124 -TerminateReason 'wallTimeout' -TerminateDetail 'x'
    $r = Fire -Copy $c -Cwd $p
    $reason = Get-BlockReason $r.Out
    Check 'an invalid EVIDENCE_MINUTES is reported in plain text with the finding' (
        $reason -match 'TEST_COMPLETION_EVIDENCE_MINUTES: 1\.\.10080 \(def 180\)') $reason
    $c = New-IsolatedHookCopy @{ TEST_COMPLETION_ADVISORY_ONLY = 'yes' }
    $p2 = New-GitRepo 'BadAdvisory'
    Write-GuardedResult -Copy $c -Root $p2 -Overall 'terminated' -ExitCode 124 -TerminateReason 'wallTimeout' -TerminateDetail 'x'
    $r = Fire -Copy $c -Cwd $p2
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'an invalid ADVISORY_ONLY falls back to advisory - a typo can never widen blocking' (
        $null -ne $doc -and $null -eq $doc.PSObject.Properties['decision'] -and
        $doc.systemMessage -match 'ADVISORY_ONLY: 0/1 \(bad->1\)') $r.Out
    $c = New-IsolatedHookCopy @{ TEST_COMPLETION_ALWAYS_REQUIRE_NOTE = '1' }
    $p3 = New-GitRepo 'AlwaysNote'
    Write-GuardedResult -Copy $c -Root $p3 -Overall 'ok'
    $r = Fire -Copy $c -Cwd $p3
    Check 'ALWAYS_REQUIRE_NOTE=1 demands a note even after a clean run' (
        $r.Out -match '"systemMessage"' -and $r.Out -notmatch '"decision"' -and (Get-BlockReason $r.Out) -match '\.ai/ note owed') $r.Out
    Add-TaggedNote -Root $p3 -Reason (Get-BlockReason $r.Out) -Body ('Full suite run through the guarded runner completed clean; recorded here because this project requires a note per run. ' +
        'Wall 1800s / idle 300s, no leaked processes observed.')
    $r = Fire -Copy $c -Cwd $p3
    Check 'ALWAYS_REQUIRE_NOTE is satisfied by a real note' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # =====================================================================
    Write-Host '--- output is always exactly one valid JSON document ---' -ForegroundColor Cyan
    $c = New-IsolatedHookCopy
    $p = New-GitRepo 'Json'
    Write-GuardedResult -Copy $c -Root $p -Overall 'terminated' -ExitCode 124 -TerminateReason 'memoryLimit' -TerminateDetail 'owned process tree reached 4096MB'
    $r = Fire -Copy $c -Cwd $p
    $doc = ConvertFrom-HookOutput $r.Out
    Check 'the blocking output parses as a single JSON document' ($null -ne $doc) $r.Out
    Check 'it is exactly one document (no concatenated objects)' (@($r.Out -split "`n" | Where-Object { $_.Trim() -ne '' }).Count -eq 1) $r.Out
    Check 'nothing is written to stderr' ($r.Err -eq '') $r.Err
    Check 'a memoryLimit termination is named too' ((Get-BlockReason $r.Out) -match 'memoryLimit') $r.Out

    # =====================================================================
    Write-Host '--- Windows PowerShell 5.1 ---' -ForegroundColor Cyan
    $c = New-IsolatedHookCopy
    $p = New-GitRepo 'Ps51'
    $r = Fire -Copy $c -Cwd $p -Exe 'powershell.exe'
    Check '5.1: silence when there is no test work' ($r.Exit -eq 0 -and $r.Out -eq '') ($r.Out + $r.Err)
    Write-ActiveMarker -Copy $c -Root $p -ProcessId $PID
    $r = Fire -Copy $c -Cwd $p -Exe 'powershell.exe'
    Check '5.1: the gate blocks with the same reason and no stderr noise' (
        $r.Exit -eq 0 -and $r.Out -match '"decision":"block"' -and (Get-BlockReason $r.Out) -match 'STILL ACTIVE' -and $r.Err -eq '') ($r.Out + '|' + $r.Err)
    $r = Fire -Copy $c -Cwd $p -Exe 'powershell.exe' -StopHookActive
    Check '5.1: stop_hook_active short-circuits identically' ($r.Exit -eq 0 -and $r.Out -eq '') ($r.Out + $r.Err)

