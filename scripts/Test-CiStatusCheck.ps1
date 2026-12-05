# Offline smoke test for the Ci-Status-Check hook: Stop-event CI verification,
# repository/remote resolution (including mismatched/ambiguous upstreams and
# detached HEAD), and the -ReportExternalBlocker exception path.
#
# The -ReportExternalBlocker exception scenario block is dot-sourced from
# _testcistatuscheckexternal.ps1 (it runs in this script's scope; execution
# order is unchanged).
#
# Fully offline and account-free: git state is built in throwaway local repos
# (remote-tracking refs are simulated with git update-ref - no fetch/push), and
# the GitHub CLI is replaced by a PATH shim (gh.ps1) that serves
# canned JSON from $env:GH_MOCK_DIR. Payloads are delivered through a real
# stdin file handle (see Test-Engine.ps1 for why pipes are not used).
#
# Usage:  pwsh -NoLogo -NoProfile -File .\scripts\Test-CiStatusCheck.ps1 [-KeepArtifacts]
# Exit code is the number of failed assertions (0 = all passed).

param([switch]$KeepArtifacts)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = $PSScriptRoot
$HooksRoot = Join-Path (Split-Path -Parent $ScriptRoot) 'hooks'
$CiHook = Join-Path $HooksRoot 'Ci-Status-Check\Ci-Status-Check.ps1'
if (-not (Test-Path -LiteralPath $CiHook -PathType Leaf)) {
    Write-Host "Hook not found: $CiHook" -ForegroundColor Red
    exit 1
}

$script:Pass = 0
$script:Fail = 0
$script:TestPreviewLength = 200
. (Join-Path $PSScriptRoot '_testlib.ps1')
. (Join-Path $PSScriptRoot '_testfindingpolicy.ps1')
Invoke-FindingPolicyRegression -Root (Split-Path -Parent $PSScriptRoot) -HookName 'Ci-Status-Check'
. (Join-Path $PSScriptRoot '_testcistatusharness.ps1')

$Work = New-TestWorkspace -Prefix 'hookmaker-cistatustest'
. (Join-Path $PSScriptRoot '_testcideadline.ps1')
Invoke-CiInstalledDeadlineRegression (Split-Path -Parent $PSScriptRoot) $Work
$OriginalLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $Work 'localappdata'
New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force | Out-Null
Write-Host ("Workspace: $Work") -ForegroundColor DarkGray

# ---- gh shim: intercepts every `gh` call in child processes ----
$ShimDir = Join-Path $Work 'ghshim'
$MockDir = Join-Path $Work 'ghmock'
New-Item -ItemType Directory -Path $ShimDir, $MockDir -Force | Out-Null
$ghMock = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '_testcistatusghshim.ps1'),[Text.Encoding]::UTF8)
[System.IO.File]::WriteAllText((Join-Path $ShimDir 'gh.ps1'), $ghMock, [Text.Encoding]::UTF8)
$pathWithoutRealGh = @($env:PATH -split ';' | Where-Object {
    $_ -ne '' -and -not (Test-Path -LiteralPath (Join-Path $_ 'gh.exe') -PathType Leaf)
})
$env:PATH = (@($ShimDir) + $pathWithoutRealGh) -join ';'
$env:GH_MOCK_DIR = $MockDir

function Set-Mock {
    # $CheckRunsJson: single-page JSON body for repos/.../commits/<sha>/check-runs
    #   (served for page 1; used when total_count == the whole set fits one page).
    # $CheckRunPages: hashtable of page number -> check-runs JSON body, for the
    #   PAGINATED check-runs endpoint (e.g. @{ '1' = ...; '2' = ... }). A page with
    #   no entry falls back to the empty {"total_count":0,"check_runs":[]} body, so
    #   a total_count that is never reached exercises the truncation fail-closed.
    # $Annotations: hashtable of check_run id -> annotations JSON array string
    #   (served for annotation page 1 of that id).
    # $AnnotationPages: hashtable of '<id>-<page>' -> annotations JSON array, for
    #   paginated annotation bodies (e.g. @{ '241-1' = ...; '241-2' = ... }).
    # $AnnotationPageExits: hashtable of '<id>-<page>' -> exit code, to make one
    #   annotation page query error (fail-closed mid-pagination).
    # $AnnotationsExitAll: when > 0, every annotations query errors with that code
    #   (used to prove the billing detector fails CLOSED on a query error).
    param([int]$AuthExit = 0, [string]$PrJson = '', [int]$PrExit = -1, [string]$RunJson = '', [string]$ExpectedSha = '',
        [string]$CheckRunsJson = '', [hashtable]$CheckRunPages = $null, [hashtable]$Annotations = $null,
        [hashtable]$AnnotationPages = $null, [hashtable]$AnnotationPageExits = $null, [int]$AnnotationsExitAll = -1)
    Remove-Item (Join-Path $MockDir '*') -Force -ErrorAction SilentlyContinue
    Set-Content (Join-Path $MockDir 'auth_exit.txt') $AuthExit
    if ($PrJson -ne '') { Set-Content (Join-Path $MockDir 'pr_list.json') $PrJson -Encoding utf8 }
    if ($PrExit -ge 0) { Set-Content (Join-Path $MockDir 'pr_exit.txt') $PrExit }
    if ($RunJson -ne '') { Set-Content (Join-Path $MockDir 'run_list.json') $RunJson -Encoding utf8 }
    if ($ExpectedSha -ne '') { Set-Content (Join-Path $MockDir 'expected_sha.txt') $ExpectedSha }
    if ($CheckRunsJson -ne '') { Set-Content (Join-Path $MockDir 'checkruns.json') $CheckRunsJson -Encoding utf8 }
    if ($null -ne $CheckRunPages) {
        foreach ($pg in $CheckRunPages.Keys) { Set-Content (Join-Path $MockDir ('checkruns-page-' + $pg + '.json')) $CheckRunPages[$pg] -Encoding utf8 }
    }
    if ($null -ne $Annotations) {
        foreach ($id in $Annotations.Keys) { Set-Content (Join-Path $MockDir ('annotations-' + $id + '.json')) $Annotations[$id] -Encoding utf8 }
    }
    if ($null -ne $AnnotationPages) {
        foreach ($k in $AnnotationPages.Keys) {
            $i = ([string]$k).LastIndexOf('-'); $id = ([string]$k).Substring(0, $i); $pg = ([string]$k).Substring($i + 1)
            Set-Content (Join-Path $MockDir ('annotations-' + $id + '-page-' + $pg + '.json')) $AnnotationPages[$k] -Encoding utf8
        }
    }
    if ($null -ne $AnnotationPageExits) {
        foreach ($k in $AnnotationPageExits.Keys) {
            $i = ([string]$k).LastIndexOf('-'); $id = ([string]$k).Substring(0, $i); $pg = ([string]$k).Substring($i + 1)
            Set-Content (Join-Path $MockDir ('annexit-' + $id + '-page-' + $pg + '.txt')) $AnnotationPageExits[$k]
        }
    }
    if ($AnnotationsExitAll -ge 0) { Set-Content (Join-Path $MockDir 'annexit.txt') $AnnotationsExitAll }
}

# GitHub's exact billing annotation, plus a canned check-runs list builder so the
# billing tests read like the real API. GitHub annotates ONE failing check-run
# when a billing block stops a run; its siblings fail with NO annotations, so
# both shapes are exercised below.
$script:BillingMessage = "The job was not started because recent account billing/payment or your spending limit needs to be increased. Please check the 'Billing & plans' section in your settings"
function New-CheckRunsJson {
    param([hashtable[]]$Runs)   # each: @{ id = '1'; conclusion = 'failure' }
    $items = @($Runs | ForEach-Object { '{"id":' + $_.id + ',"conclusion":"' + $_.conclusion + '"}' })
    return '{"total_count":' + $Runs.Count + ',"check_runs":[' + ($items -join ',') + ']}'
}
# Like New-CheckRunsJson but with an EXPLICIT total_count, so a page can carry a
# slice of a larger set (multi-page) or a deliberately-unreachable total_count
# (truncation / over-bound fail-closed tests).
function New-CheckRunsPageJson {
    param([int]$TotalCount, [hashtable[]]$Runs)
    $items = @($Runs | ForEach-Object { '{"id":' + $_.id + ',"conclusion":"' + $_.conclusion + '"}' })
    return '{"total_count":' + $TotalCount + ',"check_runs":[' + ($items -join ',') + ']}'
}
function New-BillingAnnotations {
    return '[{"annotation_level":"failure","path":".github","message":' + ($script:BillingMessage | ConvertTo-Json) + '}]'
}
function New-RealFailureAnnotations {
    return '[{"annotation_level":"failure","path":"scripts/x.ps1","message":"Process completed with exit code 1."}]'
}

# ---- helpers ----
function New-GitRepo {
    param([string]$Name, [bool]$GithubRemote = $true, [string]$PushState = 'synced', [switch]$SkipUpstreamConfig)
    $repo = Join-Path $Work $Name
    New-Item -ItemType Directory -Path $repo -Force | Out-Null
    & git -C $repo init -q -b main
    & git -C $repo config user.email 't@t'
    & git -C $repo config user.name 't'
    & git -C $repo config core.autocrlf false
    Set-Content (Join-Path $repo 'file.txt') 'v1'
    [void][IO.Directory]::CreateDirectory((Join-Path $repo '.github/workflows'))
    [IO.File]::WriteAllText((Join-Path $repo '.github/workflows/ci.yml'),"on: [workflow_dispatch]`njobs:`n  validate:`n    runs-on: windows-latest`n    steps:`n      - name: Validate`n        run: echo fixture`n",[Text.Encoding]::UTF8)
    & git -C $repo add .
    & git -C $repo commit -q -m c1
    if ($GithubRemote) {
        & git -C $repo remote add origin ('https://github.com/testowner/testrepo-' + $Name + '.git')
        # SkipUpstreamConfig leaves the remote added but skips the upstream
        # config + tracking ref, so a test can wire up its own (mismatched,
        # ambiguous, or missing) remote-tracking shape.
        if (-not $SkipUpstreamConfig) {
            # Simulate pushed state locally: remote-tracking ref + upstream config,
            # no network involved.
            & git -C $repo config branch.main.remote origin
            & git -C $repo config branch.main.merge refs/heads/main
            $head = (& git -C $repo rev-parse HEAD).Trim()
            & git -C $repo update-ref refs/remotes/origin/main $head
            if ($PushState -eq 'ahead') {
                Set-Content (Join-Path $repo 'file.txt') 'v2'
                & git -C $repo add .
                & git -C $repo commit -q -m c2
            }
        }
    }
    return $repo
}

function Get-HeadSha {
    param([string]$Repo)
    return ((& git -C $Repo rev-parse HEAD) | Out-String).Trim()
}

# Invokes Ci-Status-Check.ps1 -ReportExternalBlocker as a direct CLI action
# (not stdin-driven) with $Cwd as the process's actual working directory,
# mirroring how the agent would run it from inside the target repo.
# Copies Ci-Status-Check.ps1 + a custom .env (own _hooklib copy, since the
# hook dot-sources "..\_hooklib.ps1") - used to override EXTERNAL_BLOCKER_TTL_MINUTES.
function New-ConfiguredCiHookCopy {
    param([hashtable]$EnvOverrides)
    $dir = Join-Path $Work ('cihookcopy-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    foreach ($module in @(Get-ChildItem -LiteralPath (Split-Path -Parent $CiHook) -File | Where-Object{$_.Extension-in@('.ps1','.cs')})) { Copy-Item $module.FullName (Join-Path $dir $module.Name) }
    Copy-TestRuntimeLibraries -SourceHookLib (Join-Path $HooksRoot '_hooklib.ps1') -Destination (Join-Path $Work '_hooklib.ps1')
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($key in $EnvOverrides.Keys) { [void]$lines.Add($key + '=' + $EnvOverrides[$key]) }
    Set-Content -Path (Join-Path $dir '.env') -Value ($lines.ToArray() -join "`r`n") -Encoding utf8
    return (Join-Path $dir 'Ci-Status-Check.ps1')
}

try {
    # =====================================================================
    & {param($Root,$Helper);. $Helper;Invoke-CiApiBatchRegression -HooksRoot $Root} $HooksRoot (Join-Path $PSScriptRoot '_testcibatch.ps1')
    & {param($Root,$Helper);. $Helper;Invoke-CiQueryRegression -HooksRoot $Root} $HooksRoot (Join-Path $PSScriptRoot '_testciquery.ps1')
    & {param($Root,$Helper,$Temp);. $Helper;Invoke-CiWorkloadHostRegression -HooksRoot $Root -Work $Temp} $HooksRoot (Join-Path $PSScriptRoot '_testciworkload.ps1') $Work
    Write-Host '--- CiStatusCheck ---' -ForegroundColor Cyan
    $plainDir = Join-Path $Work 'plain'; New-Item -ItemType Directory -Path $plainDir -Force | Out-Null
    $ci = New-GitRepo 'ci1'
    $sha = Get-HeadSha $ci

    $r = Fire -HookPath $CiHook -Cwd $plainDir -EventName 'Stop'
    Check 'non-git -> silent' ($r.Out -eq '')
    $r = Fire -HookPath $CiHook -Cwd $ci -EventName 'SessionStart'
    Check 'context event -> silent (Stop-only hook)' ($r.Out -eq '')
    # stop_hook_active means "a Stop gate blocked and the agent is coming
    # back" - NOT "YOU blocked". Thirteen gates share the one flag, so a gate
    # standing down on it alone went silent for somebody else's block. This
    # gate now stands down only on its OWN re-entry.
    #
    # DEDICATED repo, deliberately not $ci: under the old contract this fired
    # and exited before touching anything. A hook that runs the full path now
    # VERIFIES the commit and saves state, which would make the later
    # "exact pushed SHA queried" assertion skip its gh query and find no
    # received_sha.txt. A pending run keeps the hook demonstrably speaking,
    # so silence here could never pass for an unrelated reason.
    $standDown = New-GitRepo 'ci-standdown'
    Set-Mock -RunJson '[{"databaseId":99,"name":"CI","workflowName":"CI","status":"in_progress","conclusion":null}]'
    $r = Fire -HookPath $CiHook -Cwd $standDown -EventName 'Stop' -Extra @{ stop_hook_active = $true }
    Check 'stop_hook_active ALONE does not stand the gate down (another gate blocked, not this one)' ($r.Out -ne '') $r.Out

    $aheadRepo = New-GitRepo 'ci-ahead' -PushState 'ahead'
    Set-Mock -RunJson '[{"databaseId":1,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]'
    $r = Fire -HookPath $CiHook -Cwd $aheadRepo -EventName 'Stop'
    Check 'unpushed HEAD (ahead) -> silent' ($r.Out -eq '')

    # success -> verified silently; second run also silent via state
    Set-Mock -RunJson '[{"databaseId":10,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]' -ExpectedSha $sha
    $r = Fire -HookPath $CiHook -Cwd $ci -EventName 'Stop'
    Check 'green execution keeps report and UI verification separate' ($r.Out -match 'systemMessage' -and $r.Out -match 'Reports/UI UNVERIFIED' -and $r.Out -notmatch '"decision"') ([string]$r.Out)
    $received = (Get-Content (Join-Path $MockDir 'received_sha.txt') -Raw).Trim()
    Check 'exact pushed SHA queried (not newest run)' ($received -eq $sha)
    Set-Mock -RunJson '[{"databaseId":11,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' -ExpectedSha $sha
    $r = Fire -HookPath $CiHook -Cwd $ci -EventName 'Stop'
    Check 'legacy verified state cannot bypass a fresh failed run' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') ([string]$r.Out)
    Check 'V102 failed CI advisory requires waiting for all jobs and fixing all failures in one batch' (
        $r.Out -match 'Wait until ALL jobs finish' -and $r.Out -match 'collect every failure' -and $r.Out -match 'fix all in one batch') ([string]$r.Out)

    . (Join-Path $PSScriptRoot '_testciwait.ps1')
    Invoke-CiWaitRegression -HooksRoot $HooksRoot -Work $Work
    . (Join-Path $PSScriptRoot '_testciretirement.ps1')
    Invoke-CiRetirementRegression -HooksRoot $HooksRoot
    Invoke-CiWaitEntryRegression
    foreach ($client in @('claude','codex')) {
        $ci2 = New-GitRepo ('wait-' + $client)
        $sha2 = Get-HeadSha $ci2
        Set-Mock -RunJson '[{"databaseId":21,"name":"CI","workflowName":"CI","status":"in_progress","conclusion":null}]' -ExpectedSha $sha2
        $r = Fire -HookPath $CiHook -Cwd $ci2 -EventName Stop -Client $client
        Check ($client + ': first pending Stop only requests silent continuation') ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match '"decision":"block"' -and $r.Out -match '\-WaitForCi' -and $r.Out -notmatch 'systemMessage|additionalContext|progress update') $r.Out
        $waitKey = & { . (Join-Path $HooksRoot '_hooklib.ps1'); Get-ShortHash ('testowner/testrepo-wait-' + $client + '|' + $sha2) }
        $waitFile = Join-Path (Join-Path $env:LOCALAPPDATA 'HookMaker/state') ('CiStatusCheck-Wait-' + $waitKey + '.json')
        Check ($client + ': fixed pending receipt exists') ([IO.File]::Exists($waitFile) -and [IO.File]::ReadAllText($waitFile) -match '"outcome":"pending"') $r.Out
        Set-Mock -RunJson '[{"databaseId":21,"name":"CI","workflowName":"CI","status":"in_progress","conclusion":null},{"databaseId":22,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' -ExpectedSha $sha2
        $r = Fire -HookPath $CiHook -Cwd $ci2 -EventName Stop -Client $client -Extra @{ session_id = 'competing-session' }
        Check ($client + ': partial failure emits no hook progress') ($r.Exit -eq 0 -and $r.Out -eq '' -and $r.Err -eq '') $r.Out
        Set-Mock -RunJson '[{"databaseId":21,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"},{"databaseId":22,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' -ExpectedSha $sha2
        $r = Fire -HookPath $CiHook -Cwd $ci2 -EventName Stop -Client $client
        Check ($client + ': one aggregate failure report is visible') ($r.Out -match 'systemMessage' -and $r.Out -match 'run 21' -and $r.Out -match 'run 22') $r.Out
        $r = Fire -HookPath $CiHook -Cwd $ci2 -EventName Stop -Client $client -Extra @{ session_id = 'competing-session' }
        Check ($client + ': terminal wake does not re-report') ($r.Exit -eq 0 -and $r.Out -eq '' -and $r.Err -eq '') $r.Out
    }

    # failure -> block with fix guidance; repeated -> cooldown silence
    $ci3 = New-GitRepo 'ci3'
    $sha3 = Get-HeadSha $ci3
    Set-Mock -RunJson '[{"databaseId":31,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' -ExpectedSha $sha3
    $r = Fire -HookPath $CiHook -Cwd $ci3 -EventName 'Stop'
    Check 'failed checks -> block with real-fix guidance' ($r.Out -match 'FAILED' -and $r.Out -match '--log-failed' -and $r.Out -match 'Preserve tests/exits')
    $r = Fire -HookPath $CiHook -Cwd $ci3 -EventName 'Stop'
    Check 'failed checks remain a completion block during cooldown' ($r.Out -match '"systemMessage"') $r.Out
    $calls = [System.IO.File]::ReadAllText((Join-Path $MockDir 'calls.txt'))
    Check 'CI binds exact-SHA raw query to repository' ($calls -match 'api\|repos/testowner/testrepo-ci3/actions/runs\?head_sha=') $calls

    # new pushed commit resets the cycle
    Set-Content (Join-Path $ci3 'file.txt') 'v3'
    & git -C $ci3 add .
    & git -C $ci3 commit -q -m c3
    $sha3b = Get-HeadSha $ci3
    & git -C $ci3 update-ref refs/remotes/origin/main $sha3b
    Set-Mock -RunJson '[{"databaseId":32,"name":"CI","workflowName":"CI","status":"completed","conclusion":"timed_out"}]' -ExpectedSha $sha3b
    $r = Fire -HookPath $CiHook -Cwd $ci3 -EventName 'Stop'
    Check 'NEW pushed commit -> re-checked; timed_out classed as infra/flaky' ($r.Out -match '"systemMessage"' -and $r.Out -match 'timed_out' -and $r.Out -match 'Classify infra/access/flake')

    # cancelled + stale also infra-classified
    $ci4 = New-GitRepo 'ci4'
    $sha4 = Get-HeadSha $ci4
    Set-Mock -RunJson '[{"databaseId":41,"name":"CI","workflowName":"CI","status":"completed","conclusion":"cancelled"},{"databaseId":42,"name":"Lint","workflowName":"Lint","status":"completed","conclusion":"stale"}]' -ExpectedSha $sha4
    $r = Fire -HookPath $CiHook -Cwd $ci4 -EventName 'Stop'
    Check 'cancelled/stale -> infra wording, rerun-once guidance' ($r.Out -match 'cancelled' -and $r.Out -match 'stale' -and $r.Out -match 'rerun')

    # ---- E-09: every listed non-green state stays non-green ----
    Write-Host '--- CiStatusCheck E-09: queued, unexpected-skip, exact-final-SHA wording ---' -ForegroundColor Cyan
    # queued (status not completed) blocks and the wording names it.
    $ciQ = New-GitRepo 'ci-queued'
    $shaQ = Get-HeadSha $ciQ
    Set-Mock -RunJson '[{"databaseId":61,"name":"CI","workflowName":"CI","status":"queued","conclusion":null}]' -ExpectedSha $shaQ
    $r = Fire -HookPath $CiHook -Cwd $ciQ -EventName 'Stop'
    Check 'E-09: a queued run requests reason-only continuation' (
        $r.Out -match '"decision":"block"' -and $r.Out -match '\-WaitForCi' -and $r.Out -notmatch 'systemMessage') $r.Out
    # EVERY completed run skipped -> nothing verified the commit -> never green.
    $ciSkip = New-GitRepo 'ci-allskip'
    $shaSkip = Get-HeadSha $ciSkip
    Set-Mock -RunJson '[{"databaseId":62,"name":"CI","workflowName":"CI","status":"completed","conclusion":"skipped"},{"databaseId":63,"name":"Lint","workflowName":"Lint","status":"completed","conclusion":"skipped"}]' -ExpectedSha $shaSkip
    $r = Fire -HookPath $CiHook -Cwd $ciSkip -EventName 'Stop'
    Check 'E-09: ALL runs skipped -> blocks, never reads as CI-green' (
        $r.Out -match '"systemMessage"' -and $r.Out -match 'Abnormal:.*skipped') $r.Out
    # A skipped companion is not an execution proof without a reviewed contract.
    $ciSkipMix = New-GitRepo 'ci-skipmix'
    $shaSkipMix = Get-HeadSha $ciSkipMix
    Set-Mock -RunJson '[{"databaseId":64,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"},{"databaseId":65,"name":"Docs","workflowName":"Docs","status":"completed","conclusion":"skipped"}]' -ExpectedSha $shaSkipMix
    $r = Fire -HookPath $CiHook -Cwd $ciSkipMix -EventName 'Stop'
    Check 'E-09: an unqualified skipped run beside success cannot certify required work' ($r.Out -match '"systemMessage"') ([string]$r.Out)
    # The failure guidance carries the exact-final-SHA / post-Ponytail contract.
    $ciSha = New-GitRepo 'ci-exactsha'
    $shaExact = Get-HeadSha $ciSha
    Set-Mock -RunJson '[{"databaseId":66,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' -ExpectedSha $shaExact `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '66'; conclusion = 'failure' })) `
        -Annotations @{ '66' = (New-RealFailureAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciSha -EventName 'Stop'
    Check 'E-09: the failure block states the EXACT-final-SHA contract incl. post-Ponytail changes' (
        $r.Out -match '"systemMessage"' -and $r.Out -match 'final pushed SHA' -and
        $r.Out -match 'post-Ponytail commits' -and $r.Out -match 'repair/validate/push, verify SHA') $r.Out
    # The external-blocker exception contract already exists - pin its wording in
    # source rather than rewriting it (E-09): the notice always states CI is NOT
    # verified green and forbids claiming CI passed.
    $ciText = [System.IO.File]::ReadAllText($CiHook)
    Check 'E-09: the external-blocker notice source states CI UNVERIFIED + never-claim-passed' (
        $ciText -match 'CI UNVERIFIED; recorded external blocker for' -and $ciText -match 'Report blocker, never green') $ciText.Substring(0, 200)
    Check 'E-09: the notice shape never uses decision:block (source pin)' (
        $ciText -match 'Neither shape ever uses `decision:block`' -or $ciText -match 'never emits `decision:block`' -or $ciText -match 'It never emits') $ciText.Substring(0, 200)

    # ---- account billing / payment block ----
    # GitHub reports every run as conclusion=failure when Actions cannot start
    # for billing, yet its OWN check-run annotation proves no job ran. This must
    # be auto-detected (never a hard block), never confused with a real failure,
    # and always fail CLOSED when it cannot be proven.
    Write-Host '--- CiStatusCheck: account billing block (annotation-proven, auto-recorded) ---' -ForegroundColor Cyan
    $billStateDir = Join-Path $env:LOCALAPPDATA 'HookMaker\state'

    # every failing check-run carries the billing annotation -> auto-recorded external blocker
    $ciBill = New-GitRepo 'ci-bill'
    $shaBill = Get-HeadSha $ciBill
    Set-Mock -RunJson '[{"databaseId":81,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"},{"databaseId":82,"name":"Lint","workflowName":"Lint","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBill `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '81'; conclusion = 'failure' }, @{id = '82'; conclusion = 'failure' })) `
        -Annotations @{ '81' = (New-BillingAnnotations); '82' = (New-BillingAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciBill -EventName 'Stop'
    Check 'billing block -> NOT a hard block' ($r.Out -notmatch '"decision":"block"') $r.Out
    Check 'billing block -> non-blocking CI-not-green context, classified account-billing' ($r.Out -match 'CI UNVERIFIED' -and $r.Out -match 'account-billing') $r.Out
    Check 'billing block -> names the payment/spend block cause' ($r.Out -match 'billing/payment' -or $r.Out -match 'spend block') $r.Out
    $billStateFile = @(Get-ChildItem -LiteralPath $billStateDir -Filter 'CiStatusCheck-External-*.txt' -ErrorAction SilentlyContinue)
    $billRecorded = $false
    foreach ($f in $billStateFile) { if ([System.IO.File]::ReadAllText($f.FullName) -match 'account-billing') { $billRecorded = $true } }
    Check 'billing block -> an external blocker was auto-recorded as account-billing' $billRecorded
    # The recorded exception persists on the very next Stop (throttled recheck)
    # and still never blocks - but the notice is NOT repeated to the same
    # session. On Claude Code a Stop additionalContext re-invokes the model, so
    # a notice on every Stop was an unbounded loop: the agent answered, stopped,
    # was re-invoked, answered again, until the user interrupted.
    $r = Fire -HookPath $CiHook -Cwd $ciBill -EventName 'Stop'
    Check 'billing block -> recorded exception persists on the next stop (no re-block)' ($r.Out -notmatch '"decision":"block"') $r.Out
    Check 'billing block -> the SAME session is not told twice (a Stop advisory re-invokes the model - bounded like a block)' ($r.Out -eq '') $r.Out

    . (Join-Path $PSScriptRoot '_testcibilling.ps1')

    # GitHub's REAL shape on a multi-job workflow: it annotates ONE check-run
    # and the rest fail carrying NO annotations at all. The original rule -
    # every failing check-run must carry the annotation - could therefore never
    # be satisfied by a matrix build, so the exception was dead exactly where it
    # was needed most. Measured on this repository 2026-09-12: 7 failing
    # check-runs, 1 annotated, 6 with none, while 21 single-job repositories on
    # the same account recorded their billing blocker correctly.
    $ciBillMulti = New-GitRepo 'ci-bill-multi'
    $shaBillMulti = Get-HeadSha $ciBillMulti
    Set-Mock -RunJson '[{"databaseId":91,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBillMulti `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '91'; conclusion = 'failure' }, @{id = '92'; conclusion = 'failure' }, @{id = '93'; conclusion = 'failure' })) `
        -Annotations @{ '91' = (New-BillingAnnotations); '92' = '[]'; '93' = '[]' }
    $r = Fire -HookPath $CiHook -Cwd $ciBillMulti -EventName 'Stop'
    Check 'multi-job billing: one annotated sibling is enough, unannotated ones do not veto' (
        $r.Out -notmatch '"decision":"block"' -and $r.Out -match 'account-billing') $r.Out

    # ...and the safety property the strict rule protected is UNCHANGED: a
    # failing check-run carrying its OWN, different failure annotation is a real
    # failure and still hard blocks, even alongside a billing-annotated sibling.
    # Without this the relaxation would let a genuine red build pass as billing.
    $ciBillMixed = New-GitRepo 'ci-bill-mixed'
    $shaBillMixed = Get-HeadSha $ciBillMixed
    Set-Mock -RunJson '[{"databaseId":95,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBillMixed `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '95'; conclusion = 'failure' }, @{id = '96'; conclusion = 'failure' })) `
        -Annotations @{ '95' = (New-BillingAnnotations); '96' = (New-RealFailureAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciBillMixed -EventName 'Stop'
    Check 'a real annotated failure beside a billing one still reports advisory' ($r.Out -match '"systemMessage"') $r.Out
    Check 'that mixed case is never recorded as an external blocker' ($r.Out -notmatch 'account-billing') $r.Out

    # No billing annotation anywhere - unannotated failures alone prove nothing
    # and must stay a genuine failure, so the relaxation cannot turn silence
    # into an excuse.
    $ciBillNone = New-GitRepo 'ci-bill-none'
    $shaBillNone = Get-HeadSha $ciBillNone
    Set-Mock -RunJson '[{"databaseId":97,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBillNone `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '97'; conclusion = 'failure' }, @{id = '98'; conclusion = 'failure' })) `
        -Annotations @{ '97' = '[]'; '98' = '[]' }
    $r = Fire -HookPath $CiHook -Cwd $ciBillNone -EventName 'Stop'
    Check 'failures with NO annotations at all are still a hard block, never billing' (
        $r.Out -match '"systemMessage"' -and $r.Out -notmatch 'account-billing') $r.Out
    $r = Fire -HookPath $CiHook -Cwd $ciBill -EventName 'Stop' -Extra @{ session_id = 'a-later-session' }
    Check 'billing block -> a NEW session is told again, still non-blocking' ($r.Out -notmatch '"decision":"block"' -and $r.Out -match 'CI UNVERIFIED') $r.Out
    $r = Fire -HookPath $CiHook -Cwd $ciBill -EventName 'Stop' -Extra @{ session_id = 'a-later-session' }
    Check 'billing block -> that session is then silent too (no slow re-arming)' ($r.Out -eq '') $r.Out
    # same case surfaces correctly in the Claude client shape too
    $ciBillC = New-GitRepo 'ci-bill-claude'
    $shaBillC = Get-HeadSha $ciBillC
    Set-Mock -RunJson '[{"databaseId":83,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBillC `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '83'; conclusion = 'failure' })) `
        -Annotations @{ '83' = (New-BillingAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciBillC -EventName 'Stop' -Client 'claude'
    Check 'billing block (Claude) -> non-continuing systemMessage, not a block' ($r.Out -match 'systemMessage' -and $r.Out -match 'account-billing' -and $r.Out -notmatch '"decision":"block"') $r.Out

    # a genuine failure (check-run present, annotation is a real error) still reports advisory
    $ciReal = New-GitRepo 'ci-real'
    $shaReal = Get-HeadSha $ciReal
    Set-Mock -RunJson '[{"databaseId":91,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaReal `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '91'; conclusion = 'failure' })) `
        -Annotations @{ '91' = (New-RealFailureAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciReal -EventName 'Stop'
    Check 'real failure (non-billing annotation) still reports advisory' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out

    # mixed: one failing check-run billing, one a real failure -> fail CLOSED (hard block)
    $ciMixed = New-GitRepo 'ci-mixed'
    $shaMixed = Get-HeadSha $ciMixed
    Set-Mock -RunJson '[{"databaseId":101,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"},{"databaseId":102,"name":"Lint","workflowName":"Lint","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaMixed `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '101'; conclusion = 'failure' }, @{id = '102'; conclusion = 'failure' })) `
        -Annotations @{ '101' = (New-BillingAnnotations); '102' = (New-RealFailureAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciMixed -EventName 'Stop'
    Check 'one failing run without the billing annotation -> hard block (fail closed)' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out

    # the annotations query itself errors -> billing not claimed, hard block (fail closed)
    $ciAnnErr = New-GitRepo 'ci-annerr'
    $shaAnnErr = Get-HeadSha $ciAnnErr
    Set-Mock -RunJson '[{"databaseId":111,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaAnnErr `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '111'; conclusion = 'failure' })) `
        -AnnotationsExitAll 1
    $r = Fire -HookPath $CiHook -Cwd $ciAnnErr -EventName 'Stop'
    Check 'annotations query error -> billing not claimed, hard block (fail closed)' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out

    # ---- account billing block: pagination safety (check-runs + annotations) ----
    # A commit can have MORE check-runs than one page, so billing is only claimed
    # after EVERY page is fetched (count == total_count) and EVERY failing run is
    # billing-annotated. Anything unverifiable within a strict page bound fails
    # CLOSED (hard block), never billing.
    Write-Host '--- CiStatusCheck: account billing block (pagination-safe) ---' -ForegroundColor Cyan

    # (A) two full pages, all failing runs billing-annotated -> billing only after
    # the complete set (count reaches total_count) is verified.
    $ciBillMP = New-GitRepo 'ci-bill-mp'
    $shaBillMP = Get-HeadSha $ciBillMP
    Set-Mock -RunJson '[{"databaseId":201,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBillMP `
        -CheckRunPages @{
            '1' = (New-CheckRunsPageJson -TotalCount 4 -Runs @(@{id = '201'; conclusion = 'failure' }, @{id = '202'; conclusion = 'failure' }))
            '2' = (New-CheckRunsPageJson -TotalCount 4 -Runs @(@{id = '203'; conclusion = 'failure' }, @{id = '204'; conclusion = 'failure' }))
        } `
        -Annotations @{ '201' = (New-BillingAnnotations); '202' = (New-BillingAnnotations); '203' = (New-BillingAnnotations); '204' = (New-BillingAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciBillMP -EventName 'Stop'
    Check 'multi-page all-billing -> billing classification after full verification' ($r.Out -notmatch '"decision":"block"' -and $r.Out -match 'CI UNVERIFIED' -and $r.Out -match 'account-billing') $r.Out

    # (B) a real failure on check-run PAGE 2 (only page 1 was billing) -> the
    # complete set contains an unannotated failure, so billing is refused (block).
    $ciMPreal = New-GitRepo 'ci-mp-realfail'
    $shaMPreal = Get-HeadSha $ciMPreal
    Set-Mock -RunJson '[{"databaseId":211,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaMPreal `
        -CheckRunPages @{
            '1' = (New-CheckRunsPageJson -TotalCount 3 -Runs @(@{id = '211'; conclusion = 'failure' }, @{id = '212'; conclusion = 'failure' }))
            '2' = (New-CheckRunsPageJson -TotalCount 3 -Runs @(@{id = '213'; conclusion = 'failure' }))
        } `
        -Annotations @{ '211' = (New-BillingAnnotations); '212' = (New-BillingAnnotations); '213' = (New-RealFailureAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciMPreal -EventName 'Stop'
    Check 'a real failure on check-run page 2 prevents billing (hard block, fail closed)' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out

    # (C) total_count above the strict bound (2000) -> cannot fully verify -> fail
    # closed BEFORE any annotation is trusted, even though the delivered runs are
    # billing-annotated.
    $ciBound = New-GitRepo 'ci-bound'
    $shaBound = Get-HeadSha $ciBound
    Set-Mock -RunJson '[{"databaseId":221,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaBound `
        -CheckRunPages @{ '1' = (New-CheckRunsPageJson -TotalCount 2001 -Runs @(@{id = '221'; conclusion = 'failure' })) } `
        -Annotations @{ '221' = (New-BillingAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciBound -EventName 'Stop'
    Check 'total_count above the safety bound -> fail closed (hard block)' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out

    # (D) total_count is 5 but only 2 runs are ever delivered (page 2 empty) ->
    # fetched count never reaches total_count -> truncation -> fail closed.
    $ciTrunc = New-GitRepo 'ci-trunc'
    $shaTrunc = Get-HeadSha $ciTrunc
    Set-Mock -RunJson '[{"databaseId":231,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaTrunc `
        -CheckRunPages @{ '1' = (New-CheckRunsPageJson -TotalCount 5 -Runs @(@{id = '231'; conclusion = 'failure' }, @{id = '232'; conclusion = 'failure' })) } `
        -Annotations @{ '231' = (New-BillingAnnotations); '232' = (New-BillingAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciTrunc -EventName 'Stop'
    Check 'fetched check-run count below total_count -> fail closed (hard block)' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out

    # (E1) the billing annotation is only on annotation PAGE 2 (page 1 is a
    # different, non-billing annotation) -> the paginator must read page 2 to find
    # it and still classify billing. Proves annotation pagination is not a no-op.
    $ciAnnP2 = New-GitRepo 'ci-annp2'
    $shaAnnP2 = Get-HeadSha $ciAnnP2
    Set-Mock -RunJson '[{"databaseId":241,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaAnnP2 `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '241'; conclusion = 'failure' })) `
        -AnnotationPages @{ '241-1' = (New-RealFailureAnnotations); '241-2' = (New-BillingAnnotations) }
    $r = Fire -HookPath $CiHook -Cwd $ciAnnP2 -EventName 'Stop'
    Check 'billing annotation found on annotation page 2 -> billing classification' ($r.Out -notmatch '"decision":"block"' -and $r.Out -match 'account-billing') $r.Out

    # (E2) annotation pagination continues past page 1 (page 1 non-billing) and
    # the page-2 query ERRORS -> fail closed (hard block). Also asserts page 2 was
    # actually queried, so this cannot pass with a page-1-only reader.
    $ciAnnErr2 = New-GitRepo 'ci-annerr2'
    $shaAnnErr2 = Get-HeadSha $ciAnnErr2
    Set-Mock -RunJson '[{"databaseId":251,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' `
        -ExpectedSha $shaAnnErr2 `
        -CheckRunsJson (New-CheckRunsJson @(@{id = '251'; conclusion = 'failure' })) `
        -AnnotationPages @{ '251-1' = (New-RealFailureAnnotations) } `
        -AnnotationPageExits @{ '251-2' = 1 }
    $r = Fire -HookPath $CiHook -Cwd $ciAnnErr2 -EventName 'Stop'
    Check 'annotation pagination error on page 2 -> fail closed (hard block)' ($r.Out -match '"systemMessage"' -and $r.Out -match 'FAILED') $r.Out
    $annCalls = [System.IO.File]::ReadAllText((Join-Path $MockDir 'calls.txt'))
    Check 'annotation pagination actually queried page 2 before failing closed' ($annCalls -match 'check-runs/251/annotations\?per_page=100&page=2') $annCalls

    # no runs yet but workflows exist -> block; no workflows at all -> verified silent
    $ci5 = New-GitRepo 'ci5'
    New-Item -ItemType Directory -Path (Join-Path $ci5 '.github\workflows') -Force | Out-Null
    Set-Content (Join-Path $ci5 '.github\workflows\ci.yml') 'name: CI'
    Set-Mock -ExpectedSha (Get-HeadSha $ci5)
    $r = Fire -HookPath $CiHook -Cwd $ci5 -EventName 'Stop'
    Check 'workflows exist, no runs yet -> reason-only wait' ($r.Out -match '"decision":"block"' -and $r.Out -match '\-WaitForCi' -and $r.Out -notmatch 'systemMessage')
    $ci6 = New-GitRepo 'ci6'
    & git -C $ci6 rm -q .github/workflows/ci.yml
    & git -C $ci6 commit -qm 'no workflow fixture'
    & git -C $ci6 update-ref refs/remotes/origin/main (Get-HeadSha $ci6)
    Set-Mock -ExpectedSha (Get-HeadSha $ci6)
    $r = Fire -HookPath $CiHook -Cwd $ci6 -EventName 'Stop'
    Check 'no workflows configured -> silent verified' ([string]::IsNullOrWhiteSpace([string]$r.Out)) ([string]$r.Out)

    # ---- B5 regression: `gh run list` returning BLANK or literal `null` (exit
    # 0) must never be silently treated as a verified/all-success commit.
    # Missing/malformed collection evidence is UNKNOWN, not a valid zero-run
    # collection. Converting either into a null pipeline previously
    # produced a 1-element array containing $null, so $runs.Count was 1 (not
    # 0) and every per-run bucket stayed empty, making $allSuccess true on zero
    # real data. Both variants must block as exact-SHA metadata UNVERIFIED,
    # never claim that malformed data proves no runs. A real `'[]'` response (no runs.json override,
    # the ci5/ci6 pair above) must keep behaving exactly as before.
    $ci5blank = New-GitRepo 'ci5blank'
    New-Item -ItemType Directory -Path (Join-Path $ci5blank '.github\workflows') -Force | Out-Null
    Set-Content (Join-Path $ci5blank '.github\workflows\ci.yml') 'name: CI'
    Set-Mock -ExpectedSha (Get-HeadSha $ci5blank)
    Set-Content -Path (Join-Path $MockDir 'run_list.json') -Value '' -NoNewline -Encoding utf8
    $r = Fire -HookPath $CiHook -Cwd $ci5blank -EventName 'Stop'
    Check 'B5: blank run stdout is silently unknown, never a verified zero-run collection' ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -eq '') $r.Out

    $ci5null = New-GitRepo 'ci5null'
    New-Item -ItemType Directory -Path (Join-Path $ci5null '.github\workflows') -Force | Out-Null
    Set-Content (Join-Path $ci5null '.github\workflows\ci.yml') 'name: CI'
    Set-Mock -RunJson 'null' -ExpectedSha (Get-HeadSha $ci5null)
    $r = Fire -HookPath $CiHook -Cwd $ci5null -EventName 'Stop'
    Check 'B5: literal null run stdout is silently unknown, never a verified zero-run collection' ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -eq '') $r.Out

    # control: a normal successful run set on the same workflows-configured
    # shape still verifies silently (the Where-Object null filter added for B5
    # never touches a real run object).
    $ci5ok = New-GitRepo 'ci5ok'
    New-Item -ItemType Directory -Path (Join-Path $ci5ok '.github\workflows') -Force | Out-Null
    # Committed simple workflow from New-GitRepo is the positive expectation.
    Set-Mock -RunJson '[{"databaseId":95,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]' -ExpectedSha (Get-HeadSha $ci5ok)
    $r = Fire -HookPath $CiHook -Cwd $ci5ok -EventName 'Stop'
    Check 'B5 control: real successful execution never claims case or UI proof' ($r.Out -match 'Reports/UI UNVERIFIED' -and $r.Out -notmatch '"decision"') ([string]$r.Out)

    # gh unauthenticated -> silent degradation (never claims verified)
    $ci7 = New-GitRepo 'ci7'
    Set-Mock -AuthExit 1
    $r = Fire -HookPath $CiHook -Cwd $ci7 -EventName 'Stop'
    Check 'gh unavailable -> silent degradation' ($r.Out -eq '')

    # =====================================================================
    Write-Host '--- CiStatusCheck: repository/remote resolution correctness (issue 3) ---' -ForegroundColor Cyan

    # Branch upstream tracks a NON-GitHub remote while `origin` is GitHub and
    # its OWN tracking ref is up to date with HEAD - must still resolve and
    # verify against origin, not misuse the mirror's ahead-count.
    $mismatchOk = New-GitRepo 'mismatch-ok' -SkipUpstreamConfig
    & git -C $mismatchOk remote add mirror 'https://gitlab.example.com/testowner/mismatch-ok.git'
    & git -C $mismatchOk config branch.main.remote mirror
    & git -C $mismatchOk config branch.main.merge refs/heads/main
    $mmSha = Get-HeadSha $mismatchOk
    & git -C $mismatchOk update-ref refs/remotes/mirror/main $mmSha
    & git -C $mismatchOk update-ref refs/remotes/origin/main $mmSha
    Set-Mock -RunJson '[{"databaseId":70,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]' -ExpectedSha $mmSha
    $r = Fire -HookPath $CiHook -Cwd $mismatchOk -EventName 'Stop'
    Check 'non-GitHub upstream + current GitHub origin verifies execution without inventing report/UI proof' ($r.Exit -eq 0 -and $r.Out -match 'CI execution verified' -and $r.Out -match 'Reports/UI UNVERIFIED' -and $r.Out -match $mmSha -and $r.Out -notmatch '"decision"') ([string]$r.Out)
    $calls = [System.IO.File]::ReadAllText((Join-Path $MockDir 'calls.txt'))
    Check 'queries the origin repository slug, not the mirror' ($calls -match 'testowner/testrepo-mismatch-ok') $calls

    # Same mismatched-upstream shape, but origin has NO matching tracking ref
    # at all - must stay silent, never claim pushed/verified off the mirror.
    $mismatchNoRef = New-GitRepo 'mismatch-noref' -SkipUpstreamConfig
    & git -C $mismatchNoRef remote add mirror 'https://gitlab.example.com/testowner/mismatch-noref.git'
    & git -C $mismatchNoRef config branch.main.remote mirror
    & git -C $mismatchNoRef config branch.main.merge refs/heads/main
    & git -C $mismatchNoRef update-ref refs/remotes/mirror/main (Get-HeadSha $mismatchNoRef)
    Set-Mock
    $r = Fire -HookPath $CiHook -Cwd $mismatchNoRef -EventName 'Stop'
    Check 'non-GitHub upstream + no origin tracking ref -> stays silent (no false pushed claim)' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # Local branch tracks a DIFFERENTLY NAMED remote branch on the correct,
    # selected remote - @{upstream} must still resolve it correctly.
    $diffBranch = New-GitRepo 'diffbranch'
    & git -C $diffBranch config branch.main.merge refs/heads/release
    $dbSha = Get-HeadSha $diffBranch
    & git -C $diffBranch update-ref refs/remotes/origin/release $dbSha
    Set-Mock -RunJson '[{"databaseId":71,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]' -ExpectedSha $dbSha
    $r = Fire -HookPath $CiHook -Cwd $diffBranch -EventName 'Stop'
    Check 'differently-named upstream branch verifies execution with a separate report/UI gap' ($r.Exit -eq 0 -and $r.Out -match 'CI execution verified' -and $r.Out -match 'Reports/UI UNVERIFIED' -and $r.Out -match $dbSha -and $r.Out -notmatch '"decision"') ([string]$r.Out)

    # Multiple GitHub remotes, no unambiguous target (neither is origin,
    # neither matches the branch's configured upstream) - must degrade silently.
    $ambiguous = New-GitRepo 'ambiguous' -SkipUpstreamConfig
    & git -C $ambiguous remote remove origin
    & git -C $ambiguous remote add alpha 'https://github.com/testowner/alpha-repo.git'
    & git -C $ambiguous remote add beta 'https://github.com/testowner/beta-repo.git'
    Set-Mock
    $r = Fire -HookPath $CiHook -Cwd $ambiguous -EventName 'Stop'
    Check 'multiple ambiguous GitHub remotes -> stays silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # Detached HEAD - no branch, must stay silent.
    $detached = New-GitRepo 'detached'
    $detSha = Get-HeadSha $detached
    & git -C $detached checkout -q --detach $detSha
    Set-Mock
    $r = Fire -HookPath $CiHook -Cwd $detached -EventName 'Stop'
    Check 'detached HEAD -> stays silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # No upstream config and no remote-tracking ref at all.
    $noRef = New-GitRepo 'norackingref' -SkipUpstreamConfig
    Set-Mock
    $r = Fire -HookPath $CiHook -Cwd $noRef -EventName 'Stop'
    Check 'no upstream config and no remote-tracking ref -> stays silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # Path containing spaces still resolves and verifies correctly.
    $spacedRepo = New-GitRepo 'repo with space'
    $spacedSha = Get-HeadSha $spacedRepo
    Set-Mock -RunJson '[{"databaseId":72,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]' -ExpectedSha $spacedSha
    $r = Fire -HookPath $CiHook -Cwd $spacedRepo -EventName 'Stop'
    Check 'project path containing spaces resolves and verifies' ([string]::IsNullOrWhiteSpace([string]$r.Out)) ([string]$r.Out)

    # -ReportExternalBlocker exception scenarios (recording, notices, invalidation).
    . (Join-Path $PSScriptRoot '_testcistatuscheckexternal.ps1')
    . (Join-Path $PSScriptRoot '_testcistatusbudget.ps1')
    . (Join-Path $PSScriptRoot '_testcistatuspaths.ps1')
    . (Join-Path $PSScriptRoot '_testciskipentry.ps1')
    . (Join-Path $PSScriptRoot '_testcistatusrunner.ps1')    # plan 046 items i and k
    . (Join-Path $PSScriptRoot '_testselfhostedrunners.ps1')
    . (Join-Path $PSScriptRoot '_testcistatusv103.ps1')

    # =====================================================================
    if (Get-Command powershell.exe -ErrorAction SilentlyContinue) {
        Write-Host '--- Windows PowerShell 5.1 ---' -ForegroundColor Cyan
        $ps51ci = New-GitRepo 'ps51ci'
        $ps51ciSha = Get-HeadSha $ps51ci
        Set-Mock -RunJson '[{"databaseId":51,"name":"CI","workflowName":"CI","status":"completed","conclusion":"failure"}]' -ExpectedSha $ps51ciSha
        $r = Fire -HookPath $CiHook -Cwd $ps51ci -EventName 'Stop' -Exe 'powershell.exe'
        Check 'CiStatusCheck under 5.1' ($r.Exit -eq 0 -and $r.Out -match '"systemMessage"')
        Set-Mock -RunJson '[{"databaseId":52,"name":"CI","workflowName":"CI","status":"completed","conclusion":"cancelled"}]' -ExpectedSha $ps51ciSha
        $r = FireExternalBlocker -Cwd $ps51ci -Classification 'github-outage' -Reason '5.1 host outage test, status page confirms it' -Exe 'powershell.exe'
        Check '-ReportExternalBlocker under 5.1' ($r.Exit -eq 0 -and $r.Out -match 'EXTERNAL CI blocker')
        $r = Fire -HookPath $CiHook -Cwd $ps51ci -EventName 'Stop' -Exe 'powershell.exe' -Client 'codex'
        Check 'external-blocker exception honored under 5.1 (Codex: non-blocking systemMessage, CI not green)' ($r.Exit -eq 0 -and $r.Out -notmatch '"decision":"block"' -and $r.Out -match '"systemMessage"' -and $r.Out -match 'CI UNVERIFIED')
        # Its own session: the Codex fire above already told session 't' (once per session).
        $r = Fire -HookPath $CiHook -Cwd $ps51ci -EventName 'Stop' -Exe 'powershell.exe' -Client 'claude' -Extra @{ session_id = 'ps51-claude' }
        Check 'external-blocker exception honored under 5.1 (Claude: non-continuing systemMessage, CI not green)' ($r.Exit -eq 0 -and $r.Out -notmatch '"decision":"block"' -and $r.Out -match 'systemMessage' -and $r.Out -notmatch 'hookSpecificOutput' -and $r.Out -match 'CI UNVERIFIED')
    }
    else {
        Write-Host '[SKIP] powershell.exe not available' -ForegroundColor Yellow
    }
}
finally {
    $env:LOCALAPPDATA = $OriginalLocalAppData
    if ($KeepArtifacts) {
        Write-Host ("Artifacts kept at: $Work") -ForegroundColor DarkGray
    }
    else {
        if (-not (Remove-TestWorkspace $Work)) { $script:Fail++ }
    }
}

Write-Host ''
$resultColor = if ($script:Fail -eq 0) { 'Green' } else { 'Red' }
Write-Host ('Result: ' + $script:Pass + ' passed, ' + $script:Fail + ' failed') -ForegroundColor $resultColor
exit $script:Fail
