# The explicit CLI owns polling. Stop only reserves continuation/reporting and
# never launches a process. A repo/SHA deadline belongs to the receipt, not a PID.
function Get-CiWaitPath {
    param([string]$StateDir, [string]$RepoSlug, [string]$Sha)
    return (Join-Path $StateDir ('CiStatusCheck-Wait-' + (Get-ShortHash ($RepoSlug.ToLowerInvariant() + '|' + $Sha)) + '.json'))
}

function Test-CiWaitOwner {
    param($Receipt)
    try {
        $owner = Get-Process -Id ([int]$Receipt.ownerPid) -ErrorAction Stop
        return (([DateTimeOffset]($owner.StartTime.ToUniversalTime())) -eq (ConvertTo-CiUtcTime $Receipt.ownerStartedUtc))
    } catch { return $false }
}

function Update-CiWaitReceipt {
    param([string]$Path, [string]$Sha, [ValidateSet('observe','continue','claim','heartbeat','close')][string]$Action,
        [int]$OwnerPid, [DateTime]$OwnerStartedUtc=[DateTime]::MinValue, [ValidateSet('success','failed','approval-required','unverified','billing','tip-moved','deadline')][string]$Outcome, [DateTime]$Now=[DateTime]::UtcNow, [switch]$NoContinuation)
    $answer = [pscustomobject]@{ Admitted=$false; Receipt=$null; Ok=$false }
    $lock=$null; $temporary=''
    try {
        # Compare instants with the same type on both PowerShell editions.
        $nowUtc = ConvertTo-CiUtcTime $Now
        if ($null -eq $nowUtc) { return $answer }
        $ownerUtc = if ($OwnerPid -gt 0 -and $OwnerStartedUtc -ne [DateTime]::MinValue) { ConvertTo-CiUtcTime $OwnerStartedUtc }
        if (-not [IO.File]::Exists($Path) -and $Action -in @('observe','heartbeat','close')) { $answer.Ok=$true; return $answer }
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do {
            try { $lock=[IO.File]::Open($Path + '.lock','OpenOrCreate','ReadWrite','None') }
            catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
        } until ($null -ne $lock -or $clock.ElapsedMilliseconds -ge 500)
        if ($null -eq $lock) { return $answer }
        $exists=[IO.File]::Exists($Path)
        if (-not $exists -and $Action -in @('observe','heartbeat','close')) { $answer.Ok=$true; return $answer }
        if ($exists) {
            if ((Get-Item -LiteralPath $Path -ErrorAction Stop).Length -gt 4096) { return $answer }
            $receipt=Read-JsonFile $Path
            if ($null -eq $receipt -or $receipt.sha -cne $Sha -or $receipt.schema -ne 1 -or $receipt.ownerPid -lt 0 -or
                $receipt.continued -isnot [bool] -or $receipt.outcome -cnotin @('pending','success','failed','approval-required','unverified','billing','tip-moved','deadline','owner-lost')) { return $answer }
        } else {
            $receipt=[pscustomobject][ordered]@{ schema=1; sha=$Sha; firstUtc=$nowUtc.ToString('o'); deadlineUtc=$nowUtc.AddMinutes(30).ToString('o'); outcome='pending'; ownerPid=0; ownerStartedUtc=''; heartbeatUtc=''; continued=$false; reporter='' }
        }
        $due=ConvertTo-CiUtcTime $receipt.deadlineUtc
        $first = ConvertTo-CiUtcTime $receipt.firstUtc
        if ($null -eq $first -or $null -eq $due -or $due -ne $first.AddMinutes(30)) { return $answer }
        $changed=-not $exists
        if ($receipt.outcome -ceq 'pending') {
            $terminal=''
            $owner=$null -ne $ownerUtc -and $receipt.ownerPid -eq $OwnerPid -and $ownerUtc -eq (ConvertTo-CiUtcTime $receipt.ownerStartedUtc)
            if ($nowUtc -ge $due) { $terminal='deadline' }
            elseif ($receipt.ownerPid -gt 0) {
                $heartbeat=ConvertTo-CiUtcTime $receipt.heartbeatUtc
                if ($null -eq $heartbeat -or $heartbeat.AddSeconds(120) -le $nowUtc -or -not (Test-CiWaitOwner $receipt)) { $terminal='owner-lost' }
            }
            if ($terminal -eq '') {
                switch ($Action) {
                    'continue' { if (-not $NoContinuation -and -not $receipt.continued -and $receipt.ownerPid -eq 0) { $receipt.continued=$true; $answer.Admitted=$true; $changed=$true } }
                    'claim' { if ($receipt.ownerPid -eq 0 -and $null -ne $ownerUtc) { $receipt.ownerPid=$OwnerPid; $receipt.ownerStartedUtc=$ownerUtc.ToString('o'); $receipt.heartbeatUtc=$nowUtc.ToString('o'); $answer.Admitted=$true; $changed=$true } }
                    'heartbeat' { if ($owner) { $receipt.heartbeatUtc=$nowUtc.ToString('o'); $answer.Admitted=$true; $changed=$true } }
                    'close' { if ($owner -or $receipt.ownerPid -eq 0) { $terminal=$Outcome } }
                }
            }
            if ($terminal -ne '') {
                $receipt.outcome=$terminal; $receipt.reporter=[guid]::NewGuid().ToString('N'); $answer.Admitted=$true; $changed=$true
            }
        }
        if ($changed) {
            $temporary=$Path+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
            [IO.File]::WriteAllText($temporary,($receipt|ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
            if ($exists) { [IO.File]::Replace($temporary,$Path,[NullString]::Value) } else { [IO.File]::Move($temporary,$Path) }
        }
        $answer.Receipt=$receipt; $answer.Ok=$true
        return $answer
    }
    catch { $answer.Admitted=$false; return $answer }
    finally {
        if ($temporary -ne '' -and [IO.File]::Exists($temporary)) { try { [IO.File]::Delete($temporary) } catch { } }
        if ($null -ne $lock) { $lock.Dispose() }
    }
}

function Get-CiWaitOutcome {
    param($Snapshot, [switch]$MovedTip)
    if ($MovedTip) { return 'tip-moved' }
    if ($null -eq $Snapshot) { return 'unverified' }
    if (Get-Field $Snapshot 'ApprovalRuns') { return 'approval-required' }
    if (Get-Field $Snapshot 'PendingRuns') { return 'pending' }
    if (Get-Field $Snapshot 'AllSuccess') { return 'success' }
    if ((Get-Field $Snapshot 'FailedRuns') -or (Get-Field $Snapshot 'InfraRuns')) { return 'failed' }
    if (Get-Field $Snapshot 'BillingRuns') { return 'billing' }
    if (Get-Field $Snapshot 'WorkloadReason') { return 'unverified' }
    if (-not (Get-Field $Snapshot 'Runs') -and (Get-Field $Snapshot 'ChecksComplete')) { return 'pending' }
    return 'unverified'
}

function Write-WaitTerminal {
    param([string]$Outcome, $Snapshot)
    $receipt = Update-CiWaitReceipt $waitPath $sha close -Outcome $Outcome
    if (-not $receipt.Ok) { $script:StopGateVerdict = 'block'; exit 0 }
    if ($null -eq $receipt.Receipt) { return }
    # A different terminal result after a closed wait still deserves its own
    # ordinary finding. Pending with a live owner belongs to that watcher.
    if (-not $receipt.Admitted -and $receipt.Receipt.outcome -cne 'pending' -and $receipt.Receipt.outcome -cne $Outcome -and $Outcome -cin @('success','failed','approval-required','billing')) { return }
    $script:StopGateVerdict = 'block'
    if ($receipt.Receipt.outcome -ceq 'success' -and $Outcome -ceq 'success') { Save-State -Outcome 'verified' -Evidence 'ci-green' }
    if ($receipt.Admitted) {
        $terminal = [string]$receipt.Receipt.outcome
        $message = Format-CiWaitReport $terminal $sha $repoSlug $Snapshot
        if ($terminal -ceq 'success' -and (Get-Field $Snapshot 'PrivateDualProof')) { $message += Get-CiRunnerRetirementAdvice -ProjectRoot $cwd -RepoSlug $repoSlug -Sha $sha -Branch $info.RemoteBranch -Snapshot $Snapshot }
        $null = Write-HookResult -EventName $eventName -Kind advisory -Message $message
    }
    if ($receipt.Receipt.outcome -cne 'pending' -and $Outcome -ceq 'success') { $script:StopGateVerdict = '' }
    exit 0
}

function Format-CiWaitReport {
    param([string]$Outcome, [string]$Sha, [string]$RepoSlug, $Snapshot)
    $prefix = 'CI ' + $RepoSlug + '@' + $Sha + ': '
    switch ($Outcome) {
        'success' { return (Get-CiVisibilityReminder $Sha) }
        'failed' {
            $failed = @(Get-Field $Snapshot 'FailedRuns') + @(Get-Field $Snapshot 'InfraRuns')
            return ($prefix + 'FAILED: ' + (($failed | Where-Object { $_ }) -join '; ') + '. Batch-fix all failures.')
        }
        'approval-required' { return ($prefix + 'workflow approval required (' + (@(Get-Field $Snapshot 'ApprovalRuns') -join '; ') + '). Ask the operator.') }
        'billing' { return ($prefix + 'BLOCKED: GitHub billing stopped CI. ' + (Get-CiCloudRecovery $RepoSlug)) }
        'tip-moved' { return ($prefix + 'UNVERIFIED: remote tip moved. Verify new SHA.') }
        'deadline' { return ($prefix + 'UNVERIFIED: wait deadline expired. ' + (Get-CiCloudRecovery $RepoSlug)) }
        'owner-lost' { return ($prefix + 'UNVERIFIED: watcher lost. Ask the operator.') }
        default { return ($prefix + 'UNVERIFIED: ' + [string](Get-Field $Snapshot 'WorkloadReason') + ' Hosted CI evidence incomplete. ' + (Get-CiCloudRecovery $RepoSlug)) }
    }
}

function Get-CiWaitRemoteTip {
    param([string]$RepoSlug, [string]$Branch)
    if (-not (Get-Command jq -ErrorAction SilentlyContinue)) { return '' }
    $sha = Get-CiRemoteTip $RepoSlug $Branch -Fresh
    if ($sha -eq '') { return '' }
    $tip=Invoke-QuietCommand -FilePath jq -ArgumentList @('-nre','--arg','sha',$sha,'$sha | select(test("^[a-f0-9]{40}$"))') -TimeoutSeconds 2
    if ($LASTEXITCODE -eq 0) { return ([string]$tip).Trim() }
    return ''
}

function Invoke-CiWaitCommand {
    param([string]$ProjectRoot,[string]$ExpectedSha)
    $info=Get-PushedHeadInfo $ProjectRoot
    if ($null -eq $info -or $info.Sha -cne $ExpectedSha -or $ExpectedSha -cnotmatch '^[a-f0-9]{40}$') {
        [Console]::Error.WriteLine('Run the CI wait from the repo at its exact pushed SHA.'); return 1
    }
    $state=Join-Path $env:LOCALAPPDATA 'HookMaker/state'
    $path=Get-CiWaitPath $state $info.RepoSlug $ExpectedSha
    $started=(Get-Process -Id $PID).StartTime.ToUniversalTime()
    $lease=Update-CiWaitReceipt $path $ExpectedSha claim -OwnerPid $PID -OwnerStartedUtc $started
    if (-not $lease.Ok) { [Console]::Error.WriteLine('Wait receipt unavailable; CI unverified.'); return 1 }
    if (-not $lease.Admitted) { return 3 }
    $snapshot=$null
    $outcome=[string]$lease.Receipt.outcome
    if ($outcome -ceq 'pending') {
        $due=ConvertTo-CiUtcTime $lease.Receipt.deadlineUtc
        do {
            $heartbeat=Update-CiWaitReceipt $path $ExpectedSha heartbeat -OwnerPid $PID -OwnerStartedUtc $started
            if (-not $heartbeat.Ok -or -not $heartbeat.Admitted) { return 1 }
            if ($heartbeat.Receipt.outcome -cne 'pending') { $outcome=[string]$heartbeat.Receipt.outcome; break }
            $seconds=[int][Math]::Min(40,[Math]::Floor(($due-[DateTime]::UtcNow).TotalSeconds))
            if ($seconds -lt 5) { $outcome='deadline'; break }
            Initialize-GhBudget -Seconds $seconds
            $script:CiApiScopeKey=$ProjectRoot+'|'+$info.RepoSlug+'|'+$ExpectedSha
            # The fixed wait bound also covers committed-input Git reads.
            $script:HookDeadlineUtc=$script:GhDeadlineUtc
            Initialize-DocsEvidenceCache -ScopeKey $script:CiApiScopeKey
            $tip=Get-CiWaitRemoteTip -RepoSlug $info.RepoSlug -Branch $info.RemoteBranch
            if ($tip -eq '') { $outcome='unverified' }
            elseif ($tip -cne $ExpectedSha) { $outcome='tip-moved' }
            else {
                $snapshot=Get-CiRunSnapshot -RepoSlug $info.RepoSlug -Sha $ExpectedSha -ProjectRoot $ProjectRoot -Branch $info.Branch -RemoteBranch $info.RemoteBranch
                $outcome=Get-CiWaitOutcome $snapshot
                if ($outcome -ceq 'success') {
                    $tip=Get-CiWaitRemoteTip -RepoSlug $info.RepoSlug -Branch $info.RemoteBranch
                    if ($tip -ceq '') { $outcome='unverified' }
                    elseif ($tip -cne $ExpectedSha) { $outcome='tip-moved' }
                }
            }
            if ($outcome -ceq 'pending') {
                $sleep=[int][Math]::Min(30000,[Math]::Max(1,($due-[DateTime]::UtcNow).TotalMilliseconds))
                Start-Sleep -Milliseconds $sleep
            }
        } while ($outcome -ceq 'pending')
        if ($heartbeat.Receipt.outcome -ceq 'pending') {
            $closed=Update-CiWaitReceipt $path $ExpectedSha close -OwnerPid $PID -OwnerStartedUtc $started -Outcome $outcome
            if (-not $closed.Ok -or -not $closed.Admitted) { return 1 }
            $outcome=[string]$closed.Receipt.outcome
        }
    }
    $message=Format-CiWaitReport $outcome $ExpectedSha $info.RepoSlug $snapshot
    if ($outcome -ceq 'success' -and (Get-Field $snapshot 'PrivateDualProof')) {
        $message += Get-CiRunnerRetirementAdvice -ProjectRoot $ProjectRoot -RepoSlug $info.RepoSlug -Sha $ExpectedSha -Branch $info.RemoteBranch -Snapshot $snapshot
    }
    [Console]::Out.WriteLine($message)
    if ($outcome -ceq 'success') { return 0 }
    return 1
}
