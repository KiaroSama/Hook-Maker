# Test-TestRunGuard.ps1 scenario block: PreToolUse RECOGNITION and the
# replacement it emits - real test commands recognised, the false-positive
# guard (total silence on ordinary work), the guarded replacement proven
# executable end to end, the HOOKMAKER_MAX_TEST_WORKERS ceiling reaching a
# real child, no double-wrapping, the blind-wait deny set, metacharacter
# survival, the hook's static safety, advisory mode, and .env handling.
#
# Dot-sourced by Test-TestRunGuard.ps1 into the caller's scope (uses its
# harness, helpers and workspace) - not a standalone suite.

    # =====================================================================
    Write-Host '--- conservative recognition: real test commands ARE recognised ---' -ForegroundColor Cyan
    $hc = New-IsolatedHookCopy
    $recognised = @(
        'pytest -q tests/',
        'python -m pytest tests/unit',
        'npm test',
        'npm run test:unit',
        # Cargo tests need local-build approval; that path is checked in _testrunguardpolicy.ps1.
        'go test ./...',
        'dotnet test MySolution.sln',
        'npx --no-install vitest run',
        'pwsh -NoProfile -File .\scripts\Run-Tests.ps1',
        'pwsh -NoProfile -File .\scripts\Test-RulesCheck.ps1',
        'CI=1 pytest -q tests/',
        'NODE_ENV=test npm test',
        'A=1 B="two words" pwsh -NoProfile -File .\scripts\Test-RulesCheck.ps1'
    )
    foreach ($command in $recognised) {
        $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command $command -LocalAppData $hc.LocalAppData
        $message = Get-Message $r.Out
        Check ('recognised as a test command: ' + $command) ($message -match 'Test-Run-Guard:.*(?:advisory|Advisory)') ($r.Out + '|' + $r.Err)
    }
    # DD-15: the printed replacement runs in a POSIX shell, where an unquoted
    # backslash is an escape - C:\tmp\x would reach the runner as C:tmpx.
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command "TMPDIR='C:\tmp\x' pytest -q" -LocalAppData $hc.LocalAppData
    Check 'a backslash in an assignment value is single-quoted in the replacement' ((Get-Message $r.Out) -match [regex]::Escape("TMPDIR='C:\tmp\x' pwsh ")) ($r.Out + '|' + $r.Err)

    # =====================================================================
    Write-Host '--- FALSE-POSITIVE GUARD: unrelated commands are TOTALLY silent ---' -ForegroundColor Cyan
    $unrelated = @(
        'git commit -m "add a test for the parser"',
        'git status --porcelain',
        'npm run build',
        'npm install --no-audit',
        'cargo fmt --check',
        'agent-desktop click button',
        'agent-desktop snapshot',
        'agent-desktop mcp',
        'agent-desktop click -- --headed',
        'rustup toolchain install 1.101.0',
        'go vet ./...',
        'dotnet build',
        'Copy-Item .\tests\fixtures\sample.json .\out\sample.json',
        'cat src/testdata/latest-test-results.txt',
        'ls ./test',
        'docker build -t app:latest .',
        'gh pr list --limit 5',
        'python .\tools\generate-test-fixtures.py',
        'code .\scripts\Test-RulesCheck.ps1',
        'echo pytest',
        'F=hooks/Test-Completion-Check/Test-Completion-Check.ps1; rm -f $F',
        'F=scripts/Test-RulesCheck.ps1 && cp $F "$TEMP/x.ps1"',
        'X=1',
        'CI=1'
    )
    foreach ($command in $unrelated) {
        $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command $command -LocalAppData $hc.LocalAppData
        Check ('total silence on: ' + $command) ($r.Exit -eq 0 -and $r.Out -eq '' -and $r.Err -eq '') ($r.Out + '|' + $r.Err)
    }

    # An unrelated command must cost no git process: the repository fingerprint
    # (three git calls) is taken only for a recognised test command. A counting
    # git.cmd shim first on PATH proves both halves; the second makes the first
    # load-bearing (the shim is really on the resolution path).
    Write-Host '--- an unrelated command spawns no git; a recognised one does ---' -ForegroundColor Cyan
    $gitShimDir = Join-Path $Work 'gitshim'
    New-Item -ItemType Directory -Path $gitShimDir -Force | Out-Null
    $gitCount = Join-Path $Work 'gitshim-count.txt'
    [System.IO.File]::WriteAllText((Join-Path $gitShimDir 'git.cmd'), ('@echo x>>"' + $gitCount + '"' + "`r`n@exit /b 128`r`n"))
    $savedPath = $env:PATH
    try {
        $env:PATH = $gitShimDir + ';' + $savedPath
        $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'echo pytest' -LocalAppData $hc.LocalAppData
        $unrelatedGit = if (Test-Path -LiteralPath $gitCount) { @(Get-Content -LiteralPath $gitCount).Count } else { 0 }
        Check 'an unrelated command runs zero git processes' ($r.Exit -eq 0 -and $unrelatedGit -eq 0) ([string]$unrelatedGit)
        $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/' -LocalAppData $hc.LocalAppData
        $recognisedGit = if (Test-Path -LiteralPath $gitCount) { @(Get-Content -LiteralPath $gitCount).Count } else { 0 }
        Check 'a recognised test command does fingerprint the repository through git' ($recognisedGit -ge 1) ([string]$recognisedGit)
    }
    finally { $env:PATH = $savedPath }

    # A here-string opener is a TOKEN: `user@"` glued to a word is plain text and
    # must not hide the next line from recognition; a real `= @'` still does.
    $glued = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command ('git commit -m "fix: mail me@"' + "`npytest -q tests/") -LocalAppData $hc.LocalAppData
    Check 'a glued @" is text: the pytest line after it is still recognised' ((Get-Message $glued.Out) -match 'Test-Run-Guard:.*(?:advisory|Advisory)') $glued.Out
    $realHere = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command ("`$x = @'`npytest -q tests/`n'@") -LocalAppData $hc.LocalAppData
    Check 'a real here-string body is still data, never a command' ($realHere.Exit -eq 0 -and $realHere.Out -eq '') $realHere.Out

    # =====================================================================
    Write-Host '--- a recognised RAW command is blocked with a VALID guarded replacement ---' -ForegroundColor Cyan
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/' -LocalAppData $hc.LocalAppData
    $message = Get-Message $r.Out
    Check 'output is exactly one parseable JSON document' (Test-IsSingleJson $r.Out) $r.Out
    Check 'Claude raw-test advisory never grants or denies permission' (($r.Out -match '"additionalContext"|"systemMessage"' -and $r.Out -notmatch '"permissionDecision"|"decision"')) $r.Out
    $replacement = Get-Replacement $message
    Check 'a replacement invocation is returned' ($replacement -ne '') $message
    Check 'the replacement uses -ArgumentsJson, NEVER -Arguments' ($replacement -match '-ArgumentsJson' -and $replacement -notmatch '-Arguments\s') $replacement
    Check 'the replacement goes through Run-Tests-Guarded.ps1' ($replacement -match 'Run-Tests-Guarded\.ps1') $replacement
    Check 'the replacement carries the wall and idle ceilings' ($replacement -match '-TimeoutSeconds 1800' -and $replacement -match '-IdleTimeoutSeconds 300') $replacement
    Check 'the replacement carries a -ResultPath the PostToolUse side can read' ($replacement -match '-ResultPath') $replacement
    Check 'the ArgumentsJson is a JSON ARRAY of the original arguments' ($replacement -match '\[\\?"-q\\?",\\?"tests/\\?"\]' -or $replacement -match '\["-q","tests/"\]') $replacement

    # POSIX assignment words are environment, not the program: the replacement
    # repeats them in front so the child still sees them.
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'CI=1 pytest -q tests/' -LocalAppData $hc.LocalAppData
    $prefixed = Get-Replacement (Get-Message $r.Out)
    Check 'an assignment-prefixed command receives the ownership advisory' (($r.Out -match '"additionalContext"|"systemMessage"' -and $r.Out -notmatch '"permissionDecision"|"decision"')) $r.Out
    Check 'the replacement starts with the same assignment' ($prefixed -match '^CI=1 pwsh -NoLogo -NoProfile -File') $prefixed
    Check 'the replacement runs pytest, not the assignment' ($prefixed -match '-FilePath "pytest"') $prefixed
    Check 'the prefixed ArgumentsJson holds only the real arguments' ($prefixed -match '\[\\?"-q\\?",\\?"tests/\\?"\]' -or $prefixed -match '\["-q","tests/"\]') $prefixed

    # The replacement is not merely plausible - the hook's OWN emitted text is
    # executed verbatim and must work. Bounded: the child exits immediately and
    # every ceiling stays in seconds.
    Write-Host '--- the hook''s own replacement text is executable end-to-end ---' -ForegroundColor Cyan
    $hcProbe = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_WALL_TIMEOUT_SECONDS = '60'; TEST_GUARD_IDLE_TIMEOUT_SECONDS = '30'; TEST_GUARD_HEARTBEAT_SECONDS = '1' }
    $probeSuite = Join-Path $Proj 'scripts\Test-Probe.ps1'
    Write-Utf8 $probeSuite "param([string]`$Tag)`nWrite-Host ('probe ran with tag=' + `$Tag)`nexit 7`n"
    $probeCommand = 'pwsh -NoProfile -File "' + $probeSuite + '" -Tag "a b|c&d"'
    $r = Fire -HookPath $hcProbe.Script -Cwd $Proj -EventName 'PreToolUse' -Command $probeCommand -LocalAppData $hcProbe.LocalAppData
    $probeReplacement = Get-Replacement (Get-Message $r.Out)
    Check 'the probe command is recognised and a replacement returned' ($probeReplacement -match '-ArgumentsJson') $probeReplacement
    $probeRunner = Join-Path $Work 'run-replacement.ps1'
    Write-Utf8 $probeRunner ($probeReplacement + "`nexit `$LASTEXITCODE`n")
    # The worker ceiling rides along on this same run - the child inherits the
    # variable, so no second process is needed. A ceiling of 1 is used because
    # it clamps on ANY machine: the natural budget is max(2, ...) >= 2, so
    # min(budget, 1) is 1 on a 2-core runner and a 32-core workstation alike.
    # Asserting against a larger ceiling would pass vacuously wherever the
    # natural budget already sat below it.
    $previousWorkerCeiling = $env:HOOKMAKER_MAX_TEST_WORKERS
    $env:HOOKMAKER_MAX_TEST_WORKERS = '1'
    try {
        $runnerProc = Start-BoundedProcess -FilePath (Get-Process -Id $PID).Path -Wait -NoNewWindow -PassThru `
            -WorkingDirectory $Proj -ArgumentList @('-NoLogo', '-NoProfile', '-File', $probeRunner)
    }
    finally {
        $env:HOOKMAKER_MAX_TEST_WORKERS = $previousWorkerCeiling
    }
    Check 'the emitted replacement runs and propagates the child exit code (7)' ($runnerProc.ExitCode -eq 7) ([string]$runnerProc.ExitCode)
    $probeResult = Join-Path $hcProbe.LocalAppData 'HookMaker\state'
    $probeResultFile = @(Get-ChildItem -LiteralPath $probeResult -Filter 'TestRunGuard-result-*.json' -ErrorAction SilentlyContinue)
    Check 'the replacement wrote its result document to the hook-declared -ResultPath' ($probeResultFile.Count -eq 1)
    Check 'the result filename is PER-RUN (key + runId), so concurrent runs never collide' (
        $probeResultFile.Count -eq 1 -and $probeResultFile[0].Name -match '^TestRunGuard-result-[a-z0-9]+-[a-z0-9]+\.json$') $(if ($probeResultFile.Count -eq 1) { $probeResultFile[0].Name } else { 'none' })
    # Everything below needs the probe's document. Indexing [0] on an empty
    # array THROWS under StrictMode, and the throw escapes this dot-sourced
    # module - so a single failed probe silently deleted every later assertion
    # in this file, including the whole redirection block. That is a false
    # green in the shape of a crash: the suite reported 3 failures and simply
    # never mentioned the ~15 checks it had stopped running. The three Checks
    # above already report the missing document; this guard keeps the module
    # alive so the rest of the file still speaks. Found 2026-09-20, on a
    # project path containing a space, which is why CI never showed it.
    if ($probeResultFile.Count -ne 1) {
        Check 'the probe document exists, so the checks that read it can run' $false (
            'no result document: ' + $probeResultFile.Count + ' found - the checks that read it were SKIPPED, not passed')
    }
    else {
        $probeDoc = Get-Content -LiteralPath $probeResultFile[0].FullName -Raw | ConvertFrom-Json
        Check 'the result document records the failure, not a pass' ($probeDoc.overall -eq 'failed' -and $probeDoc.exitCode -eq 7) $probeDoc.overall
        Check 'the metacharacter argument survived as ONE argument, unevaluated' ($probeDoc.lastProgress -match 'tag=a b\|c&d') $probeDoc.lastProgress
        Check 'the result document records no argument VALUES' (($probeDoc | ConvertTo-Json -Depth 6) -notmatch '-Tag') ([string]$probeDoc.argumentCount)
        Check 'HOOKMAKER_MAX_TEST_WORKERS clamps the reported worker budget' ($probeDoc.workerBudget -eq 1) ([string]$probeDoc.workerBudget)

        # ... and the very next PostToolUse consumes exactly that document.
        $r = Fire -HookPath $hcProbe.Script -Cwd $Proj -EventName 'PostToolUse' -Command $probeCommand -LocalAppData $hcProbe.LocalAppData
        Check 'PostToolUse reads the real document the replacement produced' ((Get-Message $r.Out) -match 'Exit=7;.*did NOT pass') $r.Out
    }

    # =====================================================================
    # HM-05: the resolved worker ceiling is ENFORCED end-to-end, not just advised.
    # =====================================================================
    Write-Host '--- the worker ceiling rides the replacement AND reaches a real child ---' -ForegroundColor Cyan

    # Unit: TEST_GUARD_MAX_WORKERS is handed to the runner as -MaxWorkers; 0 omits it.
    $hcCap = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_MAX_WORKERS = '3' }
    $rCap = Fire -HookPath $hcCap.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hcCap.LocalAppData
    $capRepl = Get-Replacement (Get-Message $rCap.Out)
    Check 'TEST_GUARD_MAX_WORKERS is passed to the runner as -MaxWorkers' ($capRepl -match '-MaxWorkers 3') $capRepl
    $rNoCap = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hc.LocalAppData
    $noCapRepl = Get-Replacement (Get-Message $rNoCap.Out)
    Check 'no cap => no -MaxWorkers flag (0 is omitted, never a guessed default)' ($noCapRepl -notmatch '-MaxWorkers') $noCapRepl

    # Integration: with the cap set and NO ambient HOOKMAKER_MAX_TEST_WORKERS, the
    # runner both REPORTS the ceiling and EXPORTS it into the child that actually
    # runs. The child prints the value it inherited, so a value of 1 can only have
    # arrived via -MaxWorkers -> Get-GuardedWorkerBudget -> the child's environment.
    $hcExport = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_MAX_WORKERS = '1'; TEST_GUARD_WALL_TIMEOUT_SECONDS = '60'; TEST_GUARD_IDLE_TIMEOUT_SECONDS = '30'; TEST_GUARD_HEARTBEAT_SECONDS = '1' }
    $workerSuite = Join-Path $Proj 'scripts\Test-WorkerProbe.ps1'
    Write-Utf8 $workerSuite "Write-Host ('WORKERS=' + `$env:HOOKMAKER_MAX_TEST_WORKERS)`nexit 0`n"
    $workerCommand = 'pwsh -NoProfile -File "' + $workerSuite + '"'
    $rExp = Fire -HookPath $hcExport.Script -Cwd $Proj -EventName 'PreToolUse' -Command $workerCommand -LocalAppData $hcExport.LocalAppData
    $expRepl = Get-Replacement (Get-Message $rExp.Out)
    Check 'the export replacement carries -MaxWorkers 1' ($expRepl -match '-MaxWorkers 1') $expRepl
    $expRunner = Join-Path $Work 'run-export.ps1'
    Write-Utf8 $expRunner ($expRepl + "`nexit `$LASTEXITCODE`n")
    $prevAmbient = $env:HOOKMAKER_MAX_TEST_WORKERS
    $env:HOOKMAKER_MAX_TEST_WORKERS = ''         # prove the value can ONLY come from -MaxWorkers
    try {
        $expProc = Start-BoundedProcess -FilePath (Get-Process -Id $PID).Path -Wait -NoNewWindow -PassThru `
            -WorkingDirectory $Proj -ArgumentList @('-NoLogo', '-NoProfile', '-File', $expRunner)
    }
    finally {
        $env:HOOKMAKER_MAX_TEST_WORKERS = $prevAmbient
    }
    Check 'the export replacement ran and propagated the child exit code (0)' ($expProc.ExitCode -eq 0) ([string]$expProc.ExitCode)
    $expFile = @(Get-ChildItem -LiteralPath (Join-Path $hcExport.LocalAppData 'HookMaker\state') -Filter 'TestRunGuard-result-*.json' -ErrorAction SilentlyContinue)
    Check 'the export run wrote its result document' ($expFile.Count -eq 1)
    # Same guard as the probe block above, same reason: a missing document must
    # fail loudly here and let the rest of the file run, never throw out of a
    # dot-sourced module and delete the assertions that follow it.
    if ($expFile.Count -ne 1) {
        Check 'the export document exists, so the checks that read it can run' $false (
            'no result document: ' + $expFile.Count + ' found - the checks that read it were SKIPPED, not passed')
    }
    else {
        $expDoc = Get-Content -LiteralPath $expFile[0].FullName -Raw | ConvertFrom-Json
        Check 'the runner resolved the ceiling from -MaxWorkers alone (workerBudget=1)' ($expDoc.workerBudget -eq 1) ([string]$expDoc.workerBudget)
        Check 'the exported ceiling reached the real child (child saw HOOKMAKER_MAX_TEST_WORKERS=1)' ($expDoc.lastProgress -match 'WORKERS=1') $expDoc.lastProgress
    }

    # =====================================================================
    Write-Host '--- an already-guarded command passes untouched (no double wrap) ---' -ForegroundColor Cyan
    . $HookLib
    $guardedFp = Get-ShortHash $Proj.ToLowerInvariant()
    $guardedCommand = 'pwsh -NoProfile -File .\scripts\Run-Tests-Guarded.ps1 -FilePath pwsh -ArgumentsJson ''["-File",".\\scripts\\Run-Tests.ps1"]'' -TimeoutSeconds 900 -ProjectFingerprint ' + $guardedFp
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command $guardedCommand -LocalAppData $hc.LocalAppData
    Check 'an already-guarded invocation is silent, never re-wrapped' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command ('pwsh -File scripts\Run-Tests-Guarded.ps1 -FilePath pytest -ArgumentsJson ''["-q"]'' -ProjectFingerprint ' + $guardedFp) -LocalAppData $hc.LocalAppData
    Check 'a guarded invocation whose payload is pytest is still not re-wrapped' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command ('CI=1 pwsh -NoLogo -NoProfile -File .\scripts\Run-Tests-Guarded.ps1 -FilePath pytest -ArgumentsJson ''["-q"]'' -ProjectFingerprint ' + $guardedFp) -LocalAppData $hc.LocalAppData
    Check 'an assignment-prefixed guarded invocation is silent, never re-wrapped' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # =====================================================================
    # HM-06: DIRECT ad hoc blind waits are denied with an EXACT safe pattern; short,
    # bounded, GNU-timeout-bounded and nested-string waits are left alone.
    # =====================================================================
    Write-Host '--- direct blind waits are denied; short/bounded/nested waits are not ---' -ForegroundColor Cyan
    function Test-BlindWait {
        param([string]$Label, [string]$Command, [bool]$ExpectDeny)
        $rb = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command $Command -LocalAppData $hc.LocalAppData
        $denied = ($rb.Exit -eq 0 -and $rb.Out -match '"additionalContext"|"systemMessage"' -and $rb.Out -notmatch '"permissionDecision"|"decision"' -and (Get-Message $rb.Out) -match '(?:blind wait:|blind delay:|unbounded always-true sleep/poll loop:)')
        if ($ExpectDeny) {
            Check ('ADVISED: ' + $Label) $denied $rb.Out
            # The message is an EXACT safe pattern (a deadline-bounded readiness
            # check), not a generic warning.
            $msg = Get-Message $rb.Out
            Check ('  ...with a deadline-bounded readiness pattern: ' + $Label) ($msg -match 'AddSeconds' -and $msg -match 'while ') $rb.Out
        }
        else {
            Check ('ALLOWED (not a blind wait): ' + $Label) ((-not $denied) -and $rb.Exit -eq 0) $rb.Out
        }
    }
    # Denied - the four forms the contract names.
    Test-BlindWait -Label 'Start-Sleep -Seconds 300'        -Command 'Start-Sleep -Seconds 300'                  -ExpectDeny $true
    Test-BlindWait -Label 'Start-Sleep 240 (positional)'    -Command 'Start-Sleep 240'                           -ExpectDeny $true
    Test-BlindWait -Label 'sleep 300 (shell)'               -Command 'sleep 300'                                 -ExpectDeny $true
    Test-BlindWait -Label 'sleep 5m (suffix -> 300s)'       -Command 'sleep 5m'                                  -ExpectDeny $true
    Test-BlindWait -Label 'timeout /t 200 (Windows delay)'  -Command 'timeout /t 200'                            -ExpectDeny $true
    Test-BlindWait -Label 'always-true poll loop, no break' -Command 'while ($true) { Start-Sleep -Seconds 1 }'  -ExpectDeny $true
    # Allowed - short, bounded, GNU-bounded, nested, or shows a deadline.
    Test-BlindWait -Label 'Start-Sleep -Seconds 5 (short)'     -Command 'Start-Sleep -Seconds 5'                                                                              -ExpectDeny $false
    Test-BlindWait -Label 'Start-Sleep -Milliseconds 200'      -Command 'Start-Sleep -Milliseconds 200'                                                                       -ExpectDeny $false
    Test-BlindWait -Label 'sleep 2 (short backoff)'            -Command 'sleep 2'                                                                                             -ExpectDeny $false
    Test-BlindWait -Label 'GNU timeout 300 bounds a command'   -Command 'timeout 300 node server.js'                                                                          -ExpectDeny $false
    Test-BlindWait -Label 'nested shell string is NOT parsed'  -Command 'bash -c "sleep 300"'                                                                                 -ExpectDeny $false
    Test-BlindWait -Label 'deadline-bounded poll loop'         -Command '$d=[DateTime]::UtcNow.AddSeconds(30); while ([DateTime]::UtcNow -lt $d) { Start-Sleep -Milliseconds 200 }' -ExpectDeny $false
    Test-BlindWait -Label 'always-true loop WITH a break'      -Command 'while ($true) { if ($ready) { break }; Start-Sleep -Seconds 1 }'                                      -ExpectDeny $false

    # HM-06 follow-up: PYTHON literal long sleeps. The tokenizer hands the quoted
    # payload over as ONE token, so the hook may regex-match it without parsing a
    # shell - but ONLY inside a segment whose program is python/python3/py.
    Test-BlindWait -Label 'python -c "time.sleep(300)"'                -Command 'python -c "time.sleep(300)"'               -ExpectDeny $true
    Test-BlindWait -Label 'python3 -c "import time; time.sleep(600)"' -Command 'python3 -c "import time; time.sleep(600)"' -ExpectDeny $true
    Test-BlindWait -Label 'py -c "time.sleep(120)"'                   -Command 'py -c "time.sleep(120)"'                   -ExpectDeny $true
    Test-BlindWait -Label 'python -c "time.sleep(1)" (below ceiling)' -Command 'python -c "time.sleep(1)"'                 -ExpectDeny $false
    Test-BlindWait -Label 'grep "time.sleep(300)" (non-python)'       -Command 'grep "time.sleep(300)" app.py'             -ExpectDeny $false
    Test-BlindWait -Label 'python script.py (no literal sleep)'       -Command 'python script.py'                          -ExpectDeny $false
    Test-BlindWait -Label 'echo time.sleep(300) (non-python)'         -Command 'echo time.sleep(300)'                      -ExpectDeny $false

    # Advisory mode reports the finding but does not block.
    $hcBlindAdv = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_ADVISORY_ONLY = '1' }
    $rAdv = Fire -HookPath $hcBlindAdv.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'Start-Sleep -Seconds 300' -LocalAppData $hcBlindAdv.LocalAppData
    Check 'advisory mode reports the blind wait but never denies' ($rAdv.Out -notmatch '"permissionDecision":"deny"' -and (Get-Message $rAdv.Out) -match 'blind wait') $rAdv.Out
    # Advisory means context only: permissionDecision "allow" would APPROVE the
    # command on both clients and skip the user's own permission prompt.
    Check 'advisory mode never approves either (no permissionDecision at all)' ($rAdv.Out -notmatch '"permissionDecision"' -and $rAdv.Exit -eq 0) $rAdv.Out
    # 0 disables the check entirely.
    $hcBlindOff = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_MAX_BLIND_SLEEP_SECONDS = '0' }
    $rOff = Fire -HookPath $hcBlindOff.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'Start-Sleep -Seconds 300' -LocalAppData $hcBlindOff.LocalAppData
    Check 'TEST_GUARD_MAX_BLIND_SLEEP_SECONDS=0 disables the check (a long sleep is allowed)' ($rOff.Out -notmatch '"permissionDecision":"deny"' -and $rOff.Exit -eq 0) $rOff.Out
    # A real test command is unaffected - the blind-wait pass never swallows it.
    $rStillTest = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hc.LocalAppData
    Check 'a real test command still gets its guarded-runner replacement (blind-wait pass did not swallow it)' ((Get-Message $rStillTest.Out) -match 'Run-Tests-Guarded') $rStillTest.Out

    # =====================================================================
    Write-Host '--- metacharacters and spaces survive into the replacement, unevaluated ---' -ForegroundColor Cyan
    $marker = Join-Path $Work 'SHOULD-NOT-EXIST.txt'
    $nasty = 'pytest -k "slow and not flaky" --junitxml "C:\out dir\r&d.xml" ; echo pwned > "' + $marker + '"'
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command $nasty -LocalAppData $hc.LocalAppData
    $message = Get-Message $r.Out
    $replacement = Get-Replacement $message
    Check 'the quoted multi-word argument survives whole' ($replacement -match 'slow and not flaky') $replacement
    Check 'the ampersand path argument survives whole' ($replacement -match 'r&d\.xml') $replacement
    Check 'the trailing shell segment is NOT folded into the test arguments' ($replacement -notmatch 'pwned') $replacement
    Check 'the hook executed nothing - the injected side effect never happened' (-not (Test-Path -LiteralPath $marker))

    # =====================================================================
    Write-Host '--- static safety: the hook never evaluates or spawns anything ---' -ForegroundColor Cyan
    # Comment lines are stripped first: the header deliberately says the words
    # "Invoke-Expression" and "shell" in prose.
    # The WHOLE hook package, not just the entry point. These are the hook's
    # execution-safety assertions (no Invoke-Expression, no Start-Process, no
    # script blocks, no call-operator on a variable); reading one file would
    # quietly stop covering everything a companion module contains, so a split
    # could weaken them to nothing while every assertion still reported green.
    $hookCode = (@(Get-ChildItem -LiteralPath (Split-Path -Parent $Hook) -File -Filter '*.ps1' | Sort-Object Name |
            ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) }) |
        Where-Object { $_.Trim() -notmatch '^#' }) -join "`n"
    Check 'no Invoke-Expression' ($hookCode -notmatch 'Invoke-Expression')
    Check 'no iex alias' ($hookCode -notmatch '(^|[^\w-])iex([^\w-]|$)')
    # AST, not a substring. The property is "this hook never EXECUTES anything
    # through Start-Process"; the NAME appearing inside a string is data, and
    # _visibility.ps1 has to carry it in both a comparison token and the refusal
    # text in order to detect it in someone else's command. A regex cannot tell
    # those apart, so it was failing on the hook that exists to ban the thing.
    # The AST form is also strictly stronger: it catches the `saps` alias, which
    # the substring check never saw.
    $startProcessCalls = New-Object System.Collections.Generic.List[string]
    foreach ($packageFile in @(Get-ChildItem -LiteralPath (Split-Path -Parent $Hook) -File -Filter '*.ps1')) {
        $fileAst = [System.Management.Automation.Language.Parser]::ParseFile($packageFile.FullName, [ref]$null, [ref]$null)
        foreach ($call in @($fileAst.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $name = $call.GetCommandName()
            if ($null -eq $name) { continue }
            if (@('start-process', 'saps') -contains $name.ToLowerInvariant()) {
                [void]$startProcessCalls.Add($packageFile.Name + ':' + $call.Extent.StartLineNumber)
            }
        }
    }
    Check 'no Start-Process INVOCATION anywhere in the hook package (the name as data is fine)' (
        $startProcessCalls.Count -eq 0) ($startProcessCalls.ToArray() -join ', ')
    Check 'no Invoke-Command / Invoke-Item' ($hookCode -notmatch 'Invoke-Command' -and $hookCode -notmatch 'Invoke-Item')
    Check 'no ScriptBlock creation' ($hookCode -notmatch 'ScriptBlock')
    Check 'no call operator on a variable' ($hookCode -notmatch '&\s*\$')
    Check 'the replacement is built with -ArgumentsJson, never -Arguments' ($hookCode -match "'-ArgumentsJson " -and $hookCode -notmatch "'-Arguments ")

    # =====================================================================
    Write-Host '--- TEST_GUARD_ADVISORY_ONLY=1 advises instead of blocking ---' -ForegroundColor Cyan
    $hcAdvisory = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_ADVISORY_ONLY = '1' }
    $r = Fire -HookPath $hcAdvisory.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hcAdvisory.LocalAppData
    $message = Get-Message $r.Out
    Check 'advisory mode never denies' ($r.Out -notmatch '"permissionDecision":"deny"' -and $r.Exit -eq 0) $r.Out
    Check 'advisory mode never approves: context only, no permissionDecision' ($r.Out -notmatch '"permissionDecision"' -and $r.Out -match '"additionalContext"') $r.Out
    Check 'advisory mode still reports the finding and the replacement' ($message -match 'ADVISORY ONLY' -and $message -match 'Run-Tests-Guarded\.ps1') $message
    Check 'advisory output is one parseable JSON document' (Test-IsSingleJson $r.Out) $r.Out

    # =====================================================================
    Write-Host '--- .env overrides reach the replacement; invalid values fall back once ---' -ForegroundColor Cyan
    $hcEnv = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_WALL_TIMEOUT_SECONDS = '600'; TEST_GUARD_IDLE_TIMEOUT_SECONDS = '45'; TEST_GUARD_MAX_MEMORY_MB = '4096' }
    $r = Fire -HookPath $hcEnv.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hcEnv.LocalAppData
    $replacement = Get-Replacement (Get-Message $r.Out)
    Check 'valid .env values are carried into the replacement' ($replacement -match '-TimeoutSeconds 600' -and $replacement -match '-IdleTimeoutSeconds 45' -and $replacement -match '-MaxMemoryMB 4096') $replacement

    $hcBad = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_WALL_TIMEOUT_SECONDS = 'forever'; TEST_GUARD_ADVISORY_ONLY = 'maybe' }
    $r1 = Fire -HookPath $hcBad.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hcBad.LocalAppData
    $message1 = Get-Message $r1.Out
    Check 'an invalid value is reported by KEY and falls back to the default' ($message1 -match 'TEST_GUARD_WALL_TIMEOUT_SECONDS' -and $message1 -match 'default=1800') $message1
    Check 'an invalid value never leaks the offending value' ($message1 -notmatch 'forever' -and $message1 -notmatch 'maybe') $message1
    Check 'an invalid value does not disable the raw-test advisory' (($r1.Out -match '"additionalContext"|"systemMessage"' -and $r1.Out -notmatch '"permissionDecision"|"decision"')) $r1.Out
    $r2 = Fire -HookPath $hcBad.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hcBad.LocalAppData
    Check 'the config complaint is reported ONCE, not on every event' ((Get-Message $r2.Out) -notmatch 'TEST_GUARD_WALL_TIMEOUT_SECONDS') $r2.Out
    $rUnrelated = Fire -HookPath $hcBad.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'git status' -LocalAppData $hcBad.LocalAppData
    Check 'a malformed .env never turns the hook into an unconditional blocker' ($rUnrelated.Exit -eq 0 -and $rUnrelated.Out -eq '') $rUnrelated.Out

    # =====================================================================
    Write-Host '--- TEST_GUARD_NEVER_GUARD and TEST_GUARD_EXTRA_TEST_COMMANDS ---' -ForegroundColor Cyan
    $hcNever = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_NEVER_GUARD = 'pytest --collect-only' }
    $r = Fire -HookPath $hcNever.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest --collect-only -q' -LocalAppData $hcNever.LocalAppData
    Check 'TEST_GUARD_NEVER_GUARD wins over recognition' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $hcExtra = New-IsolatedHookCopy -EnvOverrides @{ TEST_GUARD_EXTRA_TEST_COMMANDS = 'bazel test' }
    $r = Fire -HookPath $hcExtra.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'bazel test //...' -LocalAppData $hcExtra.LocalAppData
    Check 'TEST_GUARD_EXTRA_TEST_COMMANDS extends recognition' ((Get-Message $r.Out) -match 'Test-Run-Guard:.*(?:advisory|Advisory)') $r.Out
    $r = Fire -HookPath $hcExtra.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'bazel build //...' -LocalAppData $hcExtra.LocalAppData
    Check 'the extras do not widen recognition beyond the declared fragment' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out


    # =====================================================================
    # A shell REDIRECTION must not survive into the argument list.
    #
    # '|' was a recognised separator but '2>&1' was not, so
    #   python -m pytest tests/x.py -q 2>&1 | tail -3
    # emitted ["-m","pytest","tests/x.py","-q","2>&1"] and the replacement this
    # hook prints died with `file or directory not found: 2>&1`. Every redirection
    # form leaked the same way, operand included. The guarded runner captures both
    # streams itself, so a redirection has nothing to express here.
    Write-Host '--- redirections never reach the replacement command ---' -ForegroundColor Cyan
    $hcRedir = New-IsolatedHookCopy
    foreach ($redirCase in @(
            @{ Cmd = 'pytest -q --no-header 2>&1 | tail -3'; Expect = '["-q","--no-header"]' },
            @{ Cmd = 'pytest -q > out.txt'; Expect = '["-q"]' },
            @{ Cmd = 'pytest -q 2> err.txt'; Expect = '["-q"]' },
            @{ Cmd = 'pytest -q >> log.txt'; Expect = '["-q"]' })) {
        $rRedir = Fire -HookPath $hcRedir.Script -Cwd $Proj -EventName 'PreToolUse' -Command ([string]$redirCase.Cmd) -LocalAppData $hcRedir.LocalAppData
        $redirReplacement = Get-Replacement (Get-Message $rRedir.Out)
        $redirJson = ''
        if ($redirReplacement -match "-ArgumentsJson\s+'([^']*)'") { $redirJson = $Matches[1] }
        Check ('no redirection token survives: ' + [string]$redirCase.Cmd) (
            $redirJson -eq [string]$redirCase.Expect) ('got ' + $redirJson + ' want ' + [string]$redirCase.Expect)
    }
    # A redirection CHARACTER inside a quoted argument is data, not an operator -
    # the tokenizer already swallowed the quoted run, so it must survive intact.
    $rRedirQuoted = Fire -HookPath $hcRedir.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -k "a>b" -q' -LocalAppData $hcRedir.LocalAppData
    $redirQuotedReplacement = Get-Replacement (Get-Message $rRedirQuoted.Out)
    Check 'a redirection character inside a QUOTED argument is preserved' (
        $redirQuotedReplacement -match 'a>b') $redirQuotedReplacement

    # =====================================================================
    # Inline data blocks: a span of a command that is CONTENT, not instruction.
    # Recognition used to tokenise the whole text, so a command that merely
    # WROTE a file whose prose named a runner was blocked, and the replacement
    # it suggested was assembled out of that prose. The receiving program is
    # what decides: a shell executes its standard input and everything else
    # does not. See hooks/Test-Run-Guard/_datablocks.ps1.
    Write-Host '--- inline data blocks are data, not commands ---' -ForegroundColor Cyan
    $hcData = New-IsolatedHookCopy
    $nlD = [string][char]10
    $qD = [string][char]39

    function Test-DataBlockCase {
        param([string]$Name, [string]$Command, [bool]$ExpectRecognised)
        $rd = Fire -HookPath $hcData.Script -Cwd $Proj -EventName 'PreToolUse' -Command $Command -LocalAppData $hcData.LocalAppData
        $msg = Get-Message $rd.Out
        $seen = ($msg -match 'Test-Run-Guard:.*(?:advisory|Advisory)')
        Check $Name ($seen -eq $ExpectRecognised) ('recognised=' + $seen + ' want=' + $ExpectRecognised + ' | ' + $msg)
        return $msg
    }

    # US1 - the reported failure: writing a file whose text names a runner.
    $writeBody = "python - <<'PY'" + $nlD + "s = 'run the suite: pytest -q'" + $nlD + "open('n.md','w').write(s)" + $nlD + 'PY'
    [void](Test-DataBlockCase 'a non-shell heredoc body is NOT a test command' $writeBody $false)

    # US1/AC3 + FR-006 - the exclusion ends where the block ends, and no
    # fragment of the body may reach the replacement.
    $afterBlock = $writeBody + $nlD + 'pytest -q tests/'
    $msgAfter = Test-DataBlockCase 'a real run AFTER the terminator is still recognised' $afterBlock $true
    $jsonAfter = ''
    if ((Get-Replacement $msgAfter) -match "-ArgumentsJson\s+'([^']*)'") { $jsonAfter = $Matches[1] }
    Check 'no fragment of the excluded body reaches the replacement' (
        $jsonAfter -eq '["-q","tests/"]') ('got ' + $jsonAfter)

    # US2 + SC-005 - the guard must not be weakened. A shell really does run
    # what it is fed, directly or behind a wrapper that passes a command along.
    [void](Test-DataBlockCase 'a SHELL heredoc body is still scanned' (
        "bash <<'SH'" + $nlD + 'pytest -q' + $nlD + 'SH') $true)
    [void](Test-DataBlockCase 'a shell behind sudo is still a shell' (
        "sudo bash <<'SH'" + $nlD + 'pytest -q' + $nlD + 'SH') $true)
    [void](Test-DataBlockCase 'a wrapper switch taking an argument does not derail it' (
        "sudo -u root bash <<'SH'" + $nlD + 'pytest -q' + $nlD + 'SH') $true)
    [void](Test-DataBlockCase 'an env-assignment wrapper still resolves to the shell' (
        "env FOO=1 sh <<'SH'" + $nlD + 'pytest -q' + $nlD + 'SH') $true)
    # An unknown program is NOT transparent: the walk stops at it, and its body
    # is data. Failing this way costs a false positive, never a missed run.
    [void](Test-DataBlockCase 'an unknown program is not treated as transparent' (
        "frobnicate <<'SH'" + $nlD + 'pytest -q' + $nlD + 'SH') $false)

    # US3 - a PowerShell here-string is a VALUE, whoever receives it.
    $hereOpen = '$x = @' + $qD
    $hereClose = $qD + '@'
    $hereString = $hereOpen + $nlD + 'run pytest -q' + $nlD + $hereClose + $nlD + 'Set-Content n.md $x'
    [void](Test-DataBlockCase 'a here-string is not a test command' $hereString $false)
    [void](Test-DataBlockCase 'a real run after a here-string is recognised' (
        $hereString + $nlD + 'pytest -q') $true)
    # Here-strings are removed FIRST, so text inside one cannot open a phantom
    # heredoc that swallows the rest of the command.
    [void](Test-DataBlockCase 'a here-string cannot open a phantom heredoc' (
        $hereOpen + $nlD + "cat <<'EOF'" + $nlD + $hereClose + $nlD + 'pytest -q') $true)

    # Edge cases that belong to no single story.
    [void](Test-DataBlockCase 'an unterminated opener consumes the remainder' (
        "python - <<'PY'" + $nlD + 'pytest -q' + $nlD + '(no terminator)') $false)
    [void](Test-DataBlockCase 'two blocks: both removed, the text between them kept' (
        "cat <<'A'" + $nlD + 'pytest' + $nlD + 'A' + $nlD + 'pytest -q' + $nlD +
        "cat <<'B'" + $nlD + 'pytest' + $nlD + 'B') $true)
    [void](Test-DataBlockCase 'the <<- form allows an indented terminator' (
        "cat <<-'EOF'" + $nlD + '  pytest' + $nlD + '  EOF' + $nlD + 'pytest -q') $true)
    # A command with no block at all must be unchanged - this is SC-004 in one
    # line: if the exclusion is too wide, ordinary work breaks.
    [void](Test-DataBlockCase 'a plain test command is unaffected by the exclusion' 'pytest -q tests/' $true)

    # FR-009 - identifying blocks is linear in the text length. The bound is
    # deliberately loose: it catches catastrophic backtracking, it does not
    # measure performance, so it must not become a timing-flaky assertion.
    $bigBody = ((1..3000 | ForEach-Object { 'line ' + $_ + ' mentioning pytest' }) -join $nlD)
    $swData = [System.Diagnostics.Stopwatch]::StartNew()
    [void](Test-DataBlockCase 'a 3000-line fed-in body is still silent' (
        "python - <<'PY'" + $nlD + $bigBody + $nlD + 'PY') $false)
    $swData.Stop()
    Check ('a large fed-in body stays cheap (' + $swData.ElapsedMilliseconds + ' ms)') (
        $swData.ElapsedMilliseconds -lt 60000) ([string]$swData.ElapsedMilliseconds + ' ms')

    # FR-006 / SC-004 of feature 002 (T022): the hook-script exclusion added
    # there must not have widened into ordinary suites. A script is excluded
    # only when its parent directory equals its own base name AND a `hooks`
    # segment sits above it; neither of these qualifies, so both must still be
    # guarded. Nothing asserted this before, so nothing would have failed if a
    # later edit relaxed the rule.
    Write-Host '--- the hook-script exclusion did not widen into real suites ---' -ForegroundColor Cyan
    $hcExcl = New-IsolatedHookCopy
    foreach ($stillGuarded in @('pwsh -NoProfile -File .\scripts\Test-Wizard.ps1',
                                'pwsh -NoProfile -File .\tests\Test-Foo\Test-Foo.ps1')) {
        $rExcl = Fire -HookPath $hcExcl.Script -Cwd $Proj -EventName 'PreToolUse' -Command $stillGuarded -LocalAppData $hcExcl.LocalAppData
        Check ('FR-006: a suite outside a hook layout is still refused: ' + $stillGuarded) (
            (Get-Message $rExcl.Out) -match 'Test-Run-Guard:.*(?:advisory|Advisory)') $rExcl.Out
    }
