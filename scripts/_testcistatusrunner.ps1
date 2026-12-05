# Test-CiStatusCheck.ps1 scenario block (plan 046 items i and k):
#   i - a runner of THIS project left running after its run finished blocks once
#       with its own stop command; a run still in progress never does; WSL is
#       read only when a distro is already running and is never started;
#   k - a skip-marked documentation-only commit on a verified-green parent gets
#       a note naming that parent, recorded as docs-only-carryover (never
#       ci-green); a code file, no marker, an unverified parent or a branch with
#       required checks keeps today's wait block.
# Dot-sourced by Test-CiStatusCheck.ps1 into the caller's scope (uses its harness,
# gh shim, Set-Mock, New-GitRepo and workspace) - not a standalone suite. The
# fake gh learns the branch-protection endpoint here and forgets it in finally.

function New-PushedCiRepo {
    param([string]$Name)
    $repo = New-GitRepo $Name
    New-Item -ItemType Directory -Path (Join-Path $repo '.github\workflows') -Force | Out-Null
    Set-Content (Join-Path $repo '.github\workflows\ci.yml') "on: [push]`njobs:`n  validate:`n    runs-on: windows-latest`n    steps:`n      - name: Validate`n        run: echo fixture" -Encoding utf8
    & git -C $repo add . ; & git -C $repo commit -q -m 'ci'
    & git -C $repo update-ref refs/remotes/origin/main (Get-HeadSha $repo)
    return $repo
}
function Add-PushedCommit {
    param([string]$Repo, [hashtable]$Files, [string]$Message)
    foreach ($k in $Files.Keys) {
        $path = Join-Path $Repo $k
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        Set-Content $path $Files[$k]
    }
    & git -C $Repo add . ; & git -C $Repo commit -q -m $Message
    & git -C $Repo update-ref refs/remotes/origin/main (Get-HeadSha $Repo)
    return (Get-HeadSha $Repo)
}
function Get-CiStateLines {
    param([string]$Sha)
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'HookMaker\state') -Filter 'CiStatusCheck-*.txt' -File -ErrorAction SilentlyContinue)) {
        $lines = @([System.IO.File]::ReadAllLines($file.FullName))
        if ($lines.Count -gt 0 -and $lines[0].Trim() -eq $Sha) { return $lines }
    }
    return @()
}
function Get-CiNote { param([string]$Out) try { return [string](($Out | ConvertFrom-Json).systemMessage) } catch { return '' } }

$ghShimPath = Join-Path $ShimDir 'gh.ps1'
$ghShimOriginal = [System.IO.File]::ReadAllText($ghShimPath)
$runnerSentinel = $null
try {
    [System.IO.File]::WriteAllText($ghShimPath, (@(
                'if ($args.Count -ge 2 -and $args[0] -eq ''api'' -and [string]$args[1] -match ''/rules/branches/'') {',
                '    $f = Join-Path $env:GH_MOCK_DIR ''rules.json''',
                '    if (Test-Path $f) { Write-Output (Get-Content $f -Raw) } else { Write-Output ''[]'' }; exit 0',
                '}',
                'if ($args.Count -ge 2 -and $args[0] -eq ''api'' -and [string]$args[1] -match ''^repos/[^/]+/[^/]+/branches/[^/]+$'') {',
                '    if (Test-Path (Join-Path $env:GH_MOCK_DIR ''branch_exit.txt'')) { Write-Output ''{"message":"Not Found","status":"404"}''; exit 1 }',
                '    $f = Join-Path $env:GH_MOCK_DIR ''branch.json''',
                '    if (Test-Path $f) { Write-Output (Get-Content $f -Raw) } else { Write-Output ''{"name":"main","protected":false}'' }; exit 0',
                '}') -join "`n") + "`n" + $ghShimOriginal)
    $shim = [IO.File]::ReadAllText($ghShimPath)
    $ancestorShim = @'
if ($args.Count -ge 2 -and $args[0] -eq 'api' -and [string]$args[1] -match '^repos/([^/]+/[^/]+)/(actions/runs|commits/[^/]+/(check-runs|status))') {
    $endpoint = [string]$args[1]; $slug = $Matches[1]; $sha = ''
    if ($endpoint -match 'head_sha=([a-f0-9]{40})') { $sha = $Matches[1] }
    elseif ($endpoint -match '/commits/([a-f0-9]{40})/') { $sha = $Matches[1] }
    $baseFixture = Join-Path $env:GH_MOCK_DIR 'independent_base.txt'
    $greenBase = (Test-Path $baseFixture) -and ([IO.File]::ReadAllText($baseFixture).Trim() -eq $sha)
    foreach ($stateFile in @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'HookMaker/state') -Filter 'CiStatusCheck-*.txt' -File)) {
        $lines = @([IO.File]::ReadAllLines($stateFile.FullName))
        if ($lines.Count -ge 4 -and $lines[1] -eq 'verified' -and (($lines[3] -eq 'ci-green' -and $lines[0] -eq $sha) -or ($lines.Count -ge 5 -and $lines[3] -eq 'docs-only-carryover' -and $lines[4] -eq $sha))) { $greenBase = $true }
    }
    if ($endpoint -match '/actions/runs/([0-9]+)/attempts/1/jobs') {
        $runId=[long]$Matches[1]
        $sha=[IO.File]::ReadAllText((Join-Path $env:GH_MOCK_DIR 'ancestor-sha.txt')).Trim()
        Write-Output (@{total_count=1;jobs=@(@{id=12;check_run_url=('https://api.github.com/repos/'+$slug+'/check-runs/12');run_id=$runId;run_attempt=1;head_sha=$sha;name='validate';status='completed';conclusion='success';completed_at=[DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o');steps=@(@{number=1;name='Validate';status='completed';conclusion='success';completed_at='2026-10-17T08:59:00Z'})})}|ConvertTo-Json -Depth 8)
        exit 0
    }
    if ($endpoint -match '/actions/runs') {
        if ($greenBase) { [IO.File]::WriteAllText((Join-Path $env:GH_MOCK_DIR 'ancestor-sha.txt'),$sha,[Text.Encoding]::UTF8) }
        if (-not $greenBase -and -not(Test-Path $baseFixture)) {
            $runs=Get-Content (Join-Path $env:GH_MOCK_DIR 'run_list.json') -Raw|ConvertFrom-Json
            if(@($runs).Count-gt0){
                [IO.File]::WriteAllText((Join-Path $env:GH_MOCK_DIR 'ancestor-sha.txt'),$sha,[Text.Encoding]::UTF8)
                $expanded=@($runs|ForEach-Object{@{id=$_.databaseId;workflow_id=9;run_attempt=1;head_sha=$sha;head_repository=@{full_name=$slug};repository=@{full_name=$slug};head_branch='main';status=$_.status;conclusion=$_.conclusion;path='.github/workflows/ci.yml';event='push'}})
                @{total_count=$expanded.Count;workflow_runs=$expanded}|ConvertTo-Json -Depth 8;exit 0
            }
        }
        if (-not $greenBase) { Write-Output '{"total_count":0,"workflow_runs":[]}' }
        else { Write-Output (@{total_count=1;workflow_runs=@(@{id=70;workflow_id=9;run_attempt=1;head_sha=$sha;head_repository=@{full_name=$slug};repository=@{full_name=$slug};head_branch='main';status='completed';conclusion='success';path='.github/workflows/ci.yml';event='push'})}|ConvertTo-Json -Depth 6) }
    }
    elseif ($endpoint -match '/check-runs') { Write-Output (@{total_count=1;check_runs=@(@{id=12;head_sha=$sha;status='completed';conclusion='success'})}|ConvertTo-Json -Depth 5) }
    else { Write-Output (@{sha=$sha;total_count=0;statuses=@()}|ConvertTo-Json -Depth 4) }
    exit 0
}
'@
    [IO.File]::WriteAllText($ghShimPath, $ancestorShim + "`n" + $shim, (New-Object Text.UTF8Encoding $false))
    $green = '[{"databaseId":70,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]'

    # =====================================================================
    Write-Host '--- k: a skip-marked docs-only commit on a green parent is a note, never green ---' -ForegroundColor Cyan
    $dr = New-PushedCiRepo 'ci-docsonly'
    $parent = Get-HeadSha $dr
    Set-Mock -RunJson $green
    $null = Fire -HookPath $CiHook -Cwd $dr -EventName 'Stop'
    Check 'k fixture: the parent is recorded ci-green' ((@(Get-CiStateLines $parent) -join '|') -match '\|verified\|[^|]+\|ci-green\|\{') (@(Get-CiStateLines $parent) -join '|')
    $docSha = Add-PushedCommit -Repo $dr -Files @{ 'README.md' = 'docs v2'; 'docs\guide.md' = 'guide' } -Message 'docs: refresh the guide [skip ci]'
    Set-Mock -RunJson '[]'
    $r = Fire -HookPath $CiHook -Cwd $dr -EventName 'Stop'
    Check 'k: ancestor proof cannot satisfy latest-commit status' ($r.Out -match '"systemMessage"' -and $r.Out -notmatch '"decision"' -and $r.Out.Contains($parent) -and $r.Out.Contains($docSha) -and $r.Out -match 'UNTESTED.*Latest-status required') $r.Out
    $state = @(Get-CiStateLines $docSha)
    Check 'k: no final-SHA green or carryover authorization is published' ($state.Count -eq 0) ($state -join '|')
    $r = Fire -HookPath $CiHook -Cwd $dr -EventName 'Stop'
    Check 'k: the note is said once' ([string]::IsNullOrWhiteSpace($r.Out)) $r.Out
    $chainSha = Add-PushedCommit -Repo $dr -Files @{ 'CHANGELOG.md' = 'entry' } -Message 'docs: changelog [ci skip]'
    $r = Fire -HookPath $CiHook -Cwd $dr -EventName 'Stop'
    $chainMatches=$r.Out -match '"systemMessage"' -and $r.Out -notmatch '"decision"' -and $r.Out.Contains($parent) -and $r.Out.Contains($chainSha) -and $r.Out -match 'Latest-status required'
    if(-not$chainMatches){Write-Host ('[DIAGNOSTIC] second-docs Stop output='+$r.Out+' stderr='+$r.Err)}
    Check 'k: a second docs-only commit carries the same green parent' $chainMatches $r.Out

    foreach ($case in @(
            @{ Name = 'ci-docs-code'; Files = @{ 'README.md' = 'd'; 'tool.ps1' = 'x' }; Message = 'docs and code [skip ci]'; Why = 'a code file' },
            @{ Name = 'ci-docs-nomark'; Files = @{ 'README.md' = 'd' }; Message = 'docs: readme'; Why = 'no skip marker' },
            @{ Name = 'ci-docs-required'; Files = @{ 'README.md' = 'd' }; Message = 'docs: readme [skip ci]'; Why = 'required status checks' },
            @{ Name = 'ci-docs-ruleset'; Files = @{ 'README.md' = 'd' }; Message = 'docs: readme [skip ci]'; Why = 'a ruleset requiring checks' },
            @{ Name = 'ci-docs-unknown'; Files = @{ 'README.md' = 'd' }; Message = 'docs: readme [skip ci]'; Why = 'an unreadable protection answer (404)' },
            @{ Name = 'ci-docs-reqtxt'; Files = @{ 'requirements.txt' = 'x==1' }; Message = 'deps [skip ci]'; Why = 'a requirements.txt' })) {
        $repo = New-PushedCiRepo $case.Name
        Set-Mock -RunJson $green
        $null = Fire -HookPath $CiHook -Cwd $repo -EventName 'Stop'
        $null = Add-PushedCommit -Repo $repo -Files $case.Files -Message $case.Message
        Set-Mock -RunJson '[]'
        if ($case.Why -eq 'required status checks') { Set-Content (Join-Path $MockDir 'branch.json') '{"name":"main","protected":true,"protection":{"required_status_checks":{"enforcement_level":"everyone","contexts":["CI"]}}}' -Encoding utf8 }
        if ($case.Why -eq 'a ruleset requiring checks') { Set-Content (Join-Path $MockDir 'rules.json') '[{"type":"required_status_checks"}]' -Encoding utf8 }
        if ($case.Why -like 'an unreadable*') { Set-Content (Join-Path $MockDir 'branch_exit.txt') '1' }
        $r = Fire -HookPath $CiHook -Cwd $repo -EventName 'Stop'
        $expected = if ($case.Why -eq 'no skip marker') { $r.Out -match '"decision":"block"' -and $r.Out -match '\-WaitForCi' -and $r.Out -notmatch 'systemMessage' } else { $r.Out -match '"systemMessage"' -and $r.Out -notmatch '"decision"' -and $r.Out -match 'docs carryover UNVERIFIED' }
        Check ('k: ' + $case.Why + ' keeps the evidence block') $expected $r.Out
    }
    $unverified = New-PushedCiRepo 'ci-docs-unverified'
    $null = Add-PushedCommit -Repo $unverified -Files @{ 'README.md' = 'd' } -Message 'docs: readme [skip ci]'
    Set-Mock -RunJson '[]'
    $r = Fire -HookPath $CiHook -Cwd $unverified -EventName 'Stop'
    Check 'k: an unverified parent keeps the evidence block without fictitious waiting' ($r.Out -match '"systemMessage"' -and $r.Out -notmatch '"decision"' -and $r.Out -match 'docs carryover UNVERIFIED' -and $r.Out -notmatch 'wait briefly') $r.Out

    foreach ($client in @('claude', 'codex')) {
        $isolated = New-PushedCiRepo ('ci-docs-missing-' + $client)
        $baseSha = Get-HeadSha $isolated
        $head = Add-PushedCommit $isolated @{ 'README.md' = 'prose' } 'docs [skip ci]'
        Set-Mock -RunJson '[]'
        Set-Content (Join-Path $MockDir 'independent_base.txt') $baseSha -Encoding utf8
        if ($client -eq 'codex') {
            # The real gate wrote pending before it could discover ancestor CI.
            . (Join-Path $HooksRoot '_hooklib.ps1')
            $sp = Join-Path $env:LOCALAPPDATA ('HookMaker/state/CiStatusCheck-' + (Get-ShortHash ($isolated.ToLowerInvariant() + '|testowner/testrepo-ci-docs-missing-codex')) + '.txt')
            [IO.File]::WriteAllLines($sp, @($head, 'pending', [DateTime]::UtcNow.ToString('o'), ''), (New-Object Text.UTF8Encoding $false))
        }
        $r = Fire -HookPath $CiHook -Cwd $isolated -EventName 'Stop' -Client $client
        Check ($client + ': ancestor-only proof blocks latest-status completion without fabricated green') (
            $r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match '"systemMessage"' -and $r.Out -notmatch '"decision"' -and $r.Out.Contains($baseSha) -and $r.Out.Contains($head) -and $r.Out -match 'Latest-status required') ($r.Out+'|stderr='+$r.Err+'|exit='+$r.Exit)
        $r = Fire -HookPath $CiHook -Cwd $isolated -EventName 'Stop' -Client $client
        if ($r.Exit -ne 0 -or $r.Out -ne '' -or $r.Err -ne '') { Write-Host ('Carryover repeat failure output: '+$r.Out+'|stderr='+$r.Err+'|exit='+$r.Exit) }
        Check ($client + ': repeated carryover stays silent') ($r.Exit -eq 0 -and $r.Out -eq '' -and $r.Err -eq '') ($r.Out+'|stderr='+$r.Err+'|exit='+$r.Exit)
        $lines = @(Get-CiStateLines $head)
        Check ($client + ': no final-SHA green fabricated') ($lines.Count -eq 0 -or ($lines.Count -eq 4 -and $lines[1] -eq 'pending' -and $lines[3] -eq ''))
    }

    # =====================================================================
    Write-Host '--- i: this project''s runner left running after its run finished ---' -ForegroundColor Cyan
    $rr = New-PushedCiRepo 'ci-runner-left'
    $runnerBin = Join-Path $rr '.ci-runner-win\bin'
    New-Item -ItemType Directory -Path $runnerBin -Force | Out-Null
    $fakeListener = Join-Path $runnerBin 'Runner.Listener.exe'
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $fakeListener
    $runnerSentinel = Start-Process -FilePath $fakeListener -ArgumentList '-n 120 127.0.0.1' -WindowStyle Hidden -PassThru
    Set-Mock -RunJson '[{"databaseId":71,"name":"CI","workflowName":"CI","status":"in_progress","conclusion":null}]'
    $r = Fire -HookPath $CiHook -Cwd $rr -EventName 'Stop'
    Check 'i: a run still in progress never names the runner' ($r.Out -notmatch 'still running \(pid') $r.Out
    # A new commit: the pending report above starts a cooldown for ITS commit, in
    # which the hook does not ask again - the finished run would never be read.
    $null = Add-PushedCommit -Repo $rr -Files @{ 'done.txt' = 'x' } -Message 'done'
    Set-Mock -RunJson $green
    $r = Fire -HookPath $CiHook -Cwd $rr -EventName 'Stop'
    Check 'i: finished run + live runner of this project -> one block with its own stop command' (
        $r.Out -match '"decision"' -and $r.Out -match ('still running \(pid ' + $runnerSentinel.Id) -and $r.Out -match '\.ci-runner-win') $r.Out
    $r = Fire -HookPath $CiHook -Cwd $rr -EventName 'Stop'
    Check 'i: the same runner and commit do not block twice' ($r.Out -notmatch 'still running') $r.Out
    # A Runner.Worker exists only while a job runs: a busy runner is never flagged.
    $fakeWorker = Join-Path $runnerBin 'Runner.Worker.exe'
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $fakeWorker
    $workerSentinel = Start-Process -FilePath $fakeWorker -ArgumentList '-n 120 127.0.0.1' -WindowStyle Hidden -PassThru
    try {
        $rrBusy = Add-PushedCommit -Repo $rr -Files @{ 'more.txt' = 'x' } -Message 'more'
        Set-Mock -RunJson $green
        $r = Fire -HookPath $CiHook -Cwd $rr -EventName 'Stop'
        Check 'i: a runner busy with a job (Runner.Worker alive) is not told to stop' ($r.Out -notmatch 'still running') $r.Out
    }
    finally { try { $workerSentinel.Kill(); [void]$workerSentinel.WaitForExit(10000) } catch { } }
    Check 'i: the suite''s fake worker is gone' ($null -eq (Get-Process -Id $workerSentinel.Id -ErrorAction SilentlyContinue))
    try { $runnerSentinel.Kill(); [void]$runnerSentinel.WaitForExit(10000) } catch { }
    Check 'i: the suite''s fake runner is gone' ($null -eq (Get-Process -Id $runnerSentinel.Id -ErrorAction SilentlyContinue))
    $runnerSentinel = $null

    # WSL: read only when a distro already runs; a stopped WSL is never started.
    $wslCase = & {
        . (Join-Path (Split-Path -Parent $CiHook) '_runneralive.ps1')
        $calls = New-Object System.Collections.Generic.List[string]
        $script:WslRunning = $false; $script:WslBusy = $false
        function Test-ManualSelfHostedRepo { param($ProjectRoot) return $true }
        function Invoke-QuietCommand {
            param($FilePath, $ArgumentList, $TimeoutSeconds)
            [void]$calls.Add((@($ArgumentList) -join ' '))
            if ($ArgumentList[0] -eq '--list') { if ($script:WslRunning) { $global:LASTEXITCODE = 0; return @('Ubuntu') }; $global:LASTEXITCODE = 1; return @() }
            if ((@($ArgumentList) -join ' ') -match 'Runner\.Worker') { if ($script:WslBusy) { $global:LASTEXITCODE = 0; return @('555') }; $global:LASTEXITCODE = 1; return @() }
            $global:LASTEXITCODE = 0; return @('4321')
        }
        $stopped = Get-LiveProjectRunner -ProjectRoot (Join-Path $Work 'wsl proj')
        $stoppedPgrep = @($calls | Where-Object { $_ -like '*pgrep*' }).Count
        $script:WslRunning = $true
        $running = Get-LiveProjectRunner -ProjectRoot (Join-Path $Work 'wsl proj')
        $unnamed = @($calls | Where-Object { $_ -like '*pgrep*' -and $_ -notlike '-d Ubuntu -e pgrep*' }).Count
        $script:WslBusy = $true
        $busy = Get-LiveProjectRunner -ProjectRoot (Join-Path $Work 'wsl proj')
        [pscustomobject]@{ StoppedChecked = $stopped.Checked; StoppedPids = @($stopped.Pids).Count; StoppedPgrep = $stoppedPgrep
            RunningPids = @($running.Pids).Count; RunningStop = $running.Stop; Unnamed = $unnamed; BusyPids = @($busy.Pids).Count }
    }
    Check 'i: a stopped WSL is not probed further and holds no live runner' (
        $wslCase.StoppedChecked -and $wslCase.StoppedPids -eq 0 -and $wslCase.StoppedPgrep -eq 0) ($wslCase | ConvertTo-Json -Compress)
    Check 'i: a running WSL is read with pgrep for this project''s /srv/ci/runners/<slug>/ only' (
        $wslCase.RunningPids -eq 1 -and $wslCase.RunningStop -match "wsl.exe -d Ubuntu -e pkill -f '/srv/ci/runners/wsl-proj/'") ($wslCase | ConvertTo-Json -Compress)
    Check 'i: every WSL probe names a running distribution - the default one is never booted' ($wslCase.Unnamed -eq 0) ($wslCase | ConvertTo-Json -Compress)
    Check 'i: a WSL runner with a Runner.Worker is busy with a job and never flagged' ($wslCase.BusyPids -eq 0) ($wslCase | ConvertTo-Json -Compress)
}
finally {
    [System.IO.File]::WriteAllText($ghShimPath, $ghShimOriginal, [Text.Encoding]::UTF8)
    if ($null -ne $runnerSentinel) { try { $runnerSentinel.Kill(); [void]$runnerSentinel.WaitForExit(10000) } catch { } }
}
