# Test-TestRunGuard.ps1 scenario block: the POLICY GUIDANCE the deny text
# carries (E-04 deep-debug/test-policy bounds, the conditional UTF-8 output
# note), the hook's static safety (E-13), irrelevant events, proof that the
# real user settings are never touched, and the Windows PowerShell 5.1 host.
#
# Dot-sourced by Test-TestRunGuard.ps1 into the caller's scope (uses its
# harness, helpers and workspace) - not a standalone suite.

    # =====================================================================
    Write-Host '--- E-04: the deny text states the deep-debug/test-policy bounds (guidance only) ---' -ForegroundColor Cyan
    $hcDd = New-IsolatedHookCopy
    $rDd = Fire -HookPath $hcDd.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/' -LocalAppData $hcDd.LocalAppData
    $msgDd = Get-Message $rDd.Out
    Check 'raw tests advise without a permission decision' (($rDd.Out -match '"additionalContext"|"systemMessage"' -and $rDd.Out -notmatch '"permissionDecision"|"decision"')) $rDd.Out
    # Optimization/cadence/CI/private/local exceptions/native bounds/waits now
    # live behind one mandatory full owner before runs. These assertions prove
    # the pointer and inline owner lifetime, not private rule contents or execution.
    Check 'the deny requires complete test policy before any run' (
        $msgDd -match 'global-test-rules\.md FULL' -and $msgDd -match 'CI first: exact pushed-SHA result') $msgDd
    Check 'the deny keeps guarded lifetime and forbids background wrappers' (
        $msgDd -match 'Bounds: wall\+idle' -and $msgDd -match 'no detached owner') $msgDd
    # The cadence text is GUIDANCE on the note: it never reaches the command.
    $replDd = Get-Replacement $msgDd
    Check 'the cadence line rides the note, never the replacement command' (
        $replDd -match 'Run-Tests-Guarded\.ps1' -and $replDd -notmatch 'Cadence' -and
        $replDd -notmatch 'CI first') $replDd
    Check 'a command with no file redirect gets NO UTF-8 output note' ($msgDd -notmatch 'Text:') $msgDd

    # =====================================================================
    Write-Host '--- E-04: UTF-8 output advice only when the command VISIBLY writes a text file ---' -ForegroundColor Cyan
    $hcU1 = New-IsolatedHookCopy
    $rU1 = Fire -HookPath $hcU1.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/ > results.txt' -LocalAppData $hcU1.LocalAppData
    $msgU1 = Get-Message $rU1.Out
    Check 'a "> file" redirect on a recognised test command adds the UTF-8 output note' (
        $msgU1 -match 'Text UTF-8:' -and $msgU1 -match '-Encoding utf8' -and $msgU1 -match 'PYTHONUTF8=1') $msgU1
    Check 'the note names ONLY official syntax and forbids invented flags' (
        $msgU1 -match 'UTF-8' -and $msgU1 -match 'documented -Encoding utf8/PYTHONUTF8=1/PYTHONIOENCODING=utf-8' -and
        $msgU1 -notmatch '--encoding') $msgU1
    Check 'the note defers file validation to Utf8-Encoding-Check' ($msgU1 -match 'Utf8-Encoding-Check validates') $msgU1
    $hcU2 = New-IsolatedHookCopy
    $rU2 = Fire -HookPath $hcU2.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/ > $null' -LocalAppData $hcU2.LocalAppData
    Check 'a redirect to $null is NOT "maintained textual output" (no UTF-8 note)' ((Get-Message $rU2.Out) -notmatch 'Text:') (Get-Message $rU2.Out)
    $hcU3 = New-IsolatedHookCopy
    $rU3 = Fire -HookPath $hcU3.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q | tee out.log' -LocalAppData $hcU3.LocalAppData
    Check 'a tee into a file also gets the UTF-8 output note' ((Get-Message $rU3.Out) -match 'Text UTF-8:') (Get-Message $rU3.Out)
    # The E-04 additions must not create a NEW recognition path: an unrelated
    # command that merely redirects stays totally silent.
    $hcU4 = New-IsolatedHookCopy
    $rU4 = Fire -HookPath $hcU4.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'git status --porcelain > status.txt' -LocalAppData $hcU4.LocalAppData
    Check 'an unrelated command with a redirect is still totally silent' ($rU4.Exit -eq 0 -and $rU4.Out -eq '' -and $rU4.Err -eq '') ($rU4.Out + '|' + $rU4.Err)

    # =====================================================================
    Write-Host '--- E-13: static safety - the hook never executes commands, codewords, or skills ---' -ForegroundColor Cyan
    $trgText = [System.IO.File]::ReadAllText($Hook)
    Check 'source has no execution primitive in statement position (Start-Process/Invoke-Expression/iex)' (
        $trgText -notmatch '(?im)^\s*(Start-Process|Invoke-Expression|iex)\b') $trgText.Substring(0, 200)
    Check 'source never applies the call operator to data (no "& $var" execution path)' ($trgText -notmatch '&\s+\$') $trgText.Substring(0, 200)
    Check 'source references no slash command in statement position' ($trgText -notmatch '(?im)^\s*/(goal|ponytail)') $trgText.Substring(0, 200)

    # =====================================================================
    Write-Host '--- irrelevant events are ignored ---' -ForegroundColor Cyan
    foreach ($otherEvent in @('Stop', 'SessionStart', 'UserPromptSubmit')) {
        $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName $otherEvent -Command 'pytest -q' -LocalAppData $hc.LocalAppData
        Check ('silent on the unrelated event ' + $otherEvent) ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    }

    # =====================================================================
    Write-Host '--- real settings and real state are never touched ---' -ForegroundColor Cyan
    $realClaude = Join-Path $env:USERPROFILE '.claude\settings.json'
    $beforeBytes = if (Test-Path -LiteralPath $realClaude -PathType Leaf) { [System.IO.File]::ReadAllBytes($realClaude) } else { $null }
    $r = Fire -HookPath $hc.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q' -LocalAppData $hc.LocalAppData
    $afterBytes = if (Test-Path -LiteralPath $realClaude -PathType Leaf) { [System.IO.File]::ReadAllBytes($realClaude) } else { $null }
    $sameBytes = if ($null -eq $beforeBytes -and $null -eq $afterBytes) { $true }
    elseif ($null -eq $beforeBytes -or $null -eq $afterBytes) { $false }
    else { [System.Linq.Enumerable]::SequenceEqual([byte[]]$beforeBytes, [byte[]]$afterBytes) }
    Check 'the real ~\.claude\settings.json is byte-identical' $sameBytes

    # =====================================================================
    Write-Host '--- Windows PowerShell 5.1 ---' -ForegroundColor Cyan
    $hc51 = New-IsolatedHookCopy
    $r = Fire -HookPath $hc51.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'git status' -LocalAppData $hc51.LocalAppData -Exe 'powershell.exe'
    Check '5.1: an unrelated command is silent and error-free' ($r.Exit -eq 0 -and $r.Out -eq '' -and $r.Err -eq '') ($r.Out + '|' + $r.Err)
    $r = Fire -HookPath $hc51.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/' -LocalAppData $hc51.LocalAppData -Exe 'powershell.exe'
    $replacement = Get-Replacement (Get-Message $r.Out)
    Check '5.1: a raw test command is blocked with a valid -ArgumentsJson replacement' ($r.Err -eq '' -and $replacement -match '-ArgumentsJson') ($replacement + '|' + $r.Err)
    # The SHAPE of that JSON, not merely its presence. This assertion existed and
    # passed all along while the emitted command was unusable on this host: the
    # old `, @($Arguments) | ConvertTo-Json` is host-dependent, and 5.1 wraps the
    # comma-built array in a PSObject, emitting {"value":[...],"Count":N}. The
    # runner then rejects the hook's OWN suggestion with "must be a JSON ARRAY",
    # so on a 5.1-hosted install (the default registration) the replacement could
    # never work for any argument count. Reported from real use.
    $json51 = ''
    if ($replacement -match "-ArgumentsJson\s+'([^']*)'") { $json51 = $Matches[1] }
    Check '5.1: the emitted -ArgumentsJson is a JSON ARRAY, not a PSObject wrapper' (
        $json51 -ne '' -and $json51.TrimStart().StartsWith('[')) ('json=' + $json51)
    Check '5.1: it carries no value/Count wrapper properties' (
        $json51 -notmatch '"value"\s*:' -and $json51 -notmatch '"Count"\s*:') ('json=' + $json51)
    $roundTrip51 = @()
    try { $roundTrip51 = @($json51 | ConvertFrom-Json) } catch { }
    Check '5.1: it round-trips to the ORIGINAL arguments, in order' (
        (@($roundTrip51) -join '|') -eq '-q|tests/') ((@($roundTrip51) -join '|') + ' from ' + $json51)
    # A SINGLE argument is the case the unary comma existed to protect; prove the
    # replacement keeps it an array on this host too.
    #
    # Its OWN isolated hook copy on purpose: every PreToolUse firing writes an
    # observed record, and Get-ObservedRecord below deliberately returns $null
    # when it finds more than one. Probing on $hc51 would break that assertion -
    # and it would look like a product regression rather than test pollution.
    $hcOne51 = New-IsolatedHookCopy
    $rOne51 = Fire -HookPath $hcOne51.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest' -LocalAppData $hcOne51.LocalAppData -Exe 'powershell.exe'
    $oneReplacement51 = Get-Replacement (Get-Message $rOne51.Out)
    $oneJson51 = ''
    if ($oneReplacement51 -match "-ArgumentsJson\s+'([^']*)'") { $oneJson51 = $Matches[1] }
    Check '5.1: a single-argument command still emits a JSON ARRAY' (
        $oneJson51.TrimStart().StartsWith('[') -and $oneJson51 -notmatch '"value"\s*:') ('json=' + $oneJson51)
    # Write-ObservedRecord swallows its own errors by design, so a 5.1-only
    # breakage would otherwise be invisible. Prove the record really lands.
    $observed51 = Get-ObservedRecord $hc51.LocalAppData
    Check '5.1: the coordination handoff record is written and parseable' (
        $null -ne $observed51 -and $observed51.Document.guarded -eq $false -and
        $null -ne (ConvertTo-UtcTimeLikeConsumer $observed51.Document.observedUtc))
    $null = New-ResultDocument -LocalAppData $hc51.LocalAppData -ProjectRoot $Proj -Fields @{
        overall = 'terminated'; exitCode = 124; terminated = $true; terminateReason = 'wallTimeout'
        terminateDetail = 'exceeded the 1800s wall ceiling'; lastProgress = 'suite 2 of 9'
    }
    $r = Fire -HookPath $hc51.Script -Cwd $Proj -EventName 'PostToolUse' -Command 'pytest -q' -LocalAppData $hc51.LocalAppData -Exe 'powershell.exe'
    Check '5.1: PostToolUse reports the termination cleanly' ($r.Exit -eq 0 -and $r.Err -eq '' -and (Get-Message $r.Out) -match 'wallTimeout') ($r.Out + '|' + $r.Err)

    # =====================================================================
    Write-Host '--- V45: the deny ends with the LANGUAGE line when the session records Persian ---' -ForegroundColor Cyan
    # Its own parent directory, so the full shared library set (which the other
    # isolated copies deliberately lack) cannot change their behaviour.
    $rlRoot = Join-Path $Work 'rl-deny'
    $rlDir = Join-Path $rlRoot 'Test-Run-Guard'
    New-Item -ItemType Directory -Path $rlDir -Force | Out-Null
    Copy-HookPackage -Destination $rlDir
    Copy-TestRuntimeLibraries -SourceHookLib $HookLib -Destination (Join-Path $rlRoot '_hooklib.ps1')
    $rlLocal = Join-Path $rlRoot '_fakelocal'
    $rlState = Join-Path $rlLocal 'HookMaker\state'
    New-Item -ItemType Directory -Path $rlState -Force | Out-Null
    $rlKey = & { . $HookLib; Get-ShortHash 'sess1' }
    [System.IO.File]::WriteAllText((Join-Path $rlState ('ReplyLanguage-' + $rlKey + '.txt')), 'persian')
    $rRl = Fire -HookPath (Join-Path $rlDir 'Test-Run-Guard.ps1') -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/' -LocalAppData $rlLocal -SessionId 'sess1'
    $msgRl = Get-Message $rRl.Out
    Check 'RL-D1 the ownership advisory ends with the LANGUAGE line' (
        ($rRl.Out -match '"additionalContext"|"systemMessage"' -and $rRl.Out -notmatch '"permissionDecision"|"decision"') -and
        $msgRl.TrimEnd().EndsWith('Output is untranslated.') -and
        $msgRl -match 'LANGUAGE: replies/progress Persian') $msgRl
    [System.IO.File]::Delete((Join-Path $rlState ('ReplyLanguage-' + $rlKey + '.txt')))
    $rRl = Fire -HookPath (Join-Path $rlDir 'Test-Run-Guard.ps1') -Cwd $Proj -EventName 'PreToolUse' -Command 'pytest -q tests/' -LocalAppData $rlLocal -SessionId 'sess1'
    Check 'RL-D2 with no recorded language the deny carries no LANGUAGE line' (
        ($rRl.Out -match '"additionalContext"|"systemMessage"' -and $rRl.Out -notmatch '"permissionDecision"|"decision"') -and (Get-Message $rRl.Out) -notmatch 'LANGUAGE:') $rRl.Out


    # =====================================================================
    Write-Host '--- V106: local CI, builds and tests require current authorization ---' -ForegroundColor Cyan
    $hcLb = New-IsolatedHookCopy
    foreach ($heavy in @('cargo build --release', 'cargo build -r', 'cargo build --profile release', 'cargo zigbuild --release', 'cross build --release --target aarch64-unknown-linux-gnu', 'dotnet publish -c Release -r win-x64', 'cmake --build out --config Release', 'msbuild app.sln /p:Configuration=Release', 'GOOS=linux GOARCH=arm64 go build ./...', 'npm run build', 'dotnet build', 'pytest -q', 'python -m unittest', 'go test ./...', 'act -j test', 'circleci local execute', 'pwsh -File scripts/Run-Tests-Guarded.ps1', 'bash -lc "npm test"', 'wsl.exe -d Ubuntu -- go build ./...')) {
        $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command $heavy -LocalAppData $hcLb.LocalAppData -RequireConsent
        Check ('V106 denies local work: ' + $heavy) ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"' -and (Get-Message $rLb.Out) -match 'Local CI, tests and builds require' -and (Get-Message $rLb.Out) -match '<project>/bin/<project>\.exe') $rLb.Out
    }
    foreach ($light in @('cargo fmt --check', 'cargo fmt', 'cargo --version', 'cargo -V', 'cargo metadata', 'cargo tree', 'git diff --check', 'dotnet build --help')) {
        $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command $light -LocalAppData $hcLb.LocalAppData -RequireConsent
        Check ('V106 lightweight command not denied: ' + $light) ($rLb.Exit -eq 0 -and $rLb.Out -eq '') $rLb.Out
    }
    $hcLbAllow = New-IsolatedHookCopy -EnvOverrides @{ ALLOW_LOCAL_HEAVY_BUILD = '1'; TEST_GUARD_ADVISORY_ONLY = '1' }
    $lbState = Join-Path $hcLbAllow.LocalAppData 'HookMaker\state'; [void][IO.Directory]::CreateDirectory($lbState)
    $lbKey = & { . $HookLib; Get-ShortHash ($Proj.ToLowerInvariant() + '|owner/repo') }
    $now = [DateTime]::UtcNow.ToString('o')
    $billPath = Join-Path $lbState ('CiStatusCheck-External-' + $lbKey + '.txt')
    [IO.File]::WriteAllLines($billPath, @('sha', 'owner/repo', 'account-billing', 'spending limit reached (billing)', $now, 'fp', $now))
    $rLb = Fire -HookPath $hcLbAllow.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo build --release' -LocalAppData $hcLbAllow.LocalAppData -RequireConsent
    Check 'V106 persistent flags and billing never authorize local work' ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"') $rLb.Out
    [IO.File]::WriteAllLines($billPath, @('sha', 'owner/repo', 'runner-unavailable', 'quota exceeded', $now, 'fp', $now))
    $rLb = Fire -HookPath $hcLbAllow.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo build --release' -LocalAppData $hcLbAllow.LocalAppData -RequireConsent
    Check 'V106 quota receipt also leaves the local gate closed' ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"') $rLb.Out
    $testConsent = '::allow-local-ci "' + $Proj + '" test'
    foreach ($case in @(
        @{ Name='other repository'; Prompt=('::allow-local-ci "' + $Work + '" test') },
        @{ Name='other operation'; Prompt=('::allow-local-ci "' + $Proj + '" build') },
        @{ Name='stale task'; Prompt=$testConsent; CurrentPrompt='Check the cloud result instead' },
        @{ Name='unrelated user text'; Prompt=('Show me how to use ' + $testConsent) },
        @{ Name='assistant text'; Prompt=$testConsent; Assistant=$true }
    )) {
        $auth = @{ ConsentPrompt=$case.Prompt }; if ($case.ContainsKey('CurrentPrompt')) { $auth.CurrentPrompt=$case.CurrentPrompt }; if ($case.ContainsKey('Assistant')) { $auth.AssistantConsent=$true }
        $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo test' -LocalAppData $hcLb.LocalAppData -RequireConsent @auth
        Check ('V106 no consent from ' + $case.Name) ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"') $rLb.Out
    }
    foreach ($codex in @($false, $true)) {
        $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'dotnet build' -LocalAppData $hcLb.LocalAppData -RequireConsent -ConsentPrompt ('::allow-local-ci "' + $Proj + '" build') -NoClaudeProjectDir:$codex
        Check ('V106 current exact build consent; Codex=' + $codex) ($rLb.Exit -eq 0 -and $rLb.Out -eq '' -and $rLb.Err -eq '') ($rLb.Out + $rLb.Err)
    }
    # Exercise the recognizer in-process; the two wire tests below prove the gate.
    & {
        $guardRoot = Split-Path -Parent $hcLb.Script
        . (Join-Path $Work '_commandtokens.ps1')
        . (Join-Path $guardRoot '_commandanalysis.ps1')
        . (Join-Path $guardRoot '_localbuildguard.ps1')
        foreach ($sub in @('build', 'b', 'test', 't', 'check', 'c', 'clippy --all-targets', 'bench', 'doc', 'run', 'r', 'nextest run', 'tarpaulin', 'llvm-cov', 'package', 'publish')) {
            $hit = Get-LocalHeavyBuildSegment -Segment @(Split-CommandTokens -Text ('cargo ' + $sub))
            Check ('V104 blocks local Cargo compile: ' + $sub) ($null -ne $hit -and $hit.Kind -eq 'local-rust-compile' -and $hit.AllowBypass) $hit
        }
        foreach ($scope in @('--workspace', '-p foo', '-pfoo', '--package foo', '--package=foo', '--doc', '--release', '--profile dev', '--profile=dev', '--dry-run', '-n', '-h', '--help')) {
            Check ('V104 allows scoped/preview clean: ' + $scope) ($null -eq (Get-LocalHeavyBuildSegment -Segment @(Split-CommandTokens -Text ('cargo clean ' + $scope))))
        }
        foreach ($unscope in @('--manifest-path Cargo.toml', '-v -q', '--profile', '-p', '--manifest-path --workspace', '-- --workspace')) {
            $hit = Get-LocalHeavyBuildSegment -Segment @(Split-CommandTokens -Text ('cargo clean ' + $unscope))
            Check ('V104 clean needs real scope or preview: ' + $unscope) ($null -ne $hit -and $hit.Kind -eq 'bare-cargo-clean' -and -not $hit.AllowBypass) $hit
        }
    }
    $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo test' -LocalAppData $hcLb.LocalAppData -RequireConsent
    $cargoMsg = Get-Message $rLb.Out
    Check 'V104 debug cargo test denies with cache-safe alternatives' ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"' -and $cargoMsg -match '24\.16 GB' -and $cargoMsg -match 'cargo fmt --check' -and $cargoMsg -match 'git diff --check') $rLb.Out
    $rLb = Fire -HookPath $hcLbAllow.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo test --all' -LocalAppData $hcLbAllow.LocalAppData
    Check 'V104 approved cargo test still reaches the test advisory' ((Get-Message $rLb.Out) -match 'Test-Run-Guard:.*advisory') $rLb.Out
    $rLb = Fire -HookPath $hcLbAllow.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo build; cargo clean' -LocalAppData $hcLbAllow.LocalAppData -SessionId 'v104-clean-retry'
    Check 'V104 bare clean denies even with explicit compile approval' ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"' -and (Get-Message $rLb.Out) -match 'shared build-dir for every project.*cargo clean --workspace.*cargo clean -p <package>.*--dry-run') $rLb.Out
    $rLb = Fire -HookPath $hcLbAllow.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'cargo build; cargo clean' -LocalAppData $hcLbAllow.LocalAppData -SessionId 'v104-clean-retry'
    Check 'V104 an identical bare clean retry still denies' ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"') $rLb.Out
    foreach ($command in @('rustfmt +stable src/main.rs', 'cargo +stable fmt --check', 'rustup update stable', 'rustup toolchain install stable', 'rustup install stable', 'rustc +stable -V', 'clippy +stable --version', 'cargo-clippy +stable --version', 'rustdoc +stable --version', 'cargo +stable fmt --check')) {
        $rLb = Fire -HookPath $hcLbAllow.Script -Cwd $Proj -EventName 'PreToolUse' -Command $command -LocalAppData $hcLbAllow.LocalAppData -SessionId 'v105-stable'
        $message = Get-Message $rLb.Out
        Check ('V105 stable toolchain denied despite build approval: ' + $command) ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"' -and
            $message.Contains('1.100.1-x86_64-pc-windows-msvc') -and $message.Contains('1.100.1-x86_64-unknown-linux-gnu') -and
            $message.Contains('rustup set auto-install disable') -and $message.Contains('rustup toolchain uninstall <old>')) $rLb.Out
    }
    $approvedDesktop = New-IsolatedHookCopy -EnvOverrides @{ ALLOW_AGENT_DESKTOP_HEADED = 'true' }
    foreach ($command in @('agent-desktop --headed click button', 'agent-desktop mcp --headed', '"G:\Program Files\agent-desktop\agent-desktop.exe" click --headed button')) {
        $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command $command -LocalAppData $hcLb.LocalAppData
        $message = Get-Message $rLb.Out
        Check ('V105 autonomous headed desktop denied: ' + $command) ($rLb.Out -match '"permissionDecision"\s*:\s*"deny"' -and
            $message.Contains('Cross-platform Headless (semantic_api)') -and $message.Contains('POLICY_DENIED or ACTION_NOT_SUPPORTED')) $rLb.Out
    }
    $rLb = Fire -HookPath $approvedDesktop.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'agent-desktop mcp --headed' -LocalAppData $approvedDesktop.LocalAppData
    Check 'V105 explicit headed approval allows desktop mode' ($rLb.Exit -eq 0 -and $rLb.Out -eq '' -and $rLb.Err -eq '') $rLb.Out
    $rLb = Fire -HookPath $hcLb.Script -Cwd $Proj -EventName 'PreToolUse' -Command 'gh run watch 123; sleep 300' -LocalAppData $hcLb.LocalAppData
    Check 'V103 blind CI wait hint names installed jq (jq-1.8.2) and gh --jq' ((Get-Message $rLb.Out) -match 'jq-1\.8\.2' -and (Get-Message $rLb.Out) -match 'gh --jq') $rLb.Out
