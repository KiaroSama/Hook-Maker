# The Stop integration below uses the suite's offline gh shim. Receipt and clock
# cases call the production coordinator in-process without starting a watcher.
function Invoke-CiWaitEntryRegression {
    $repo = New-GitRepo 'wait-cli'; $sha = Get-HeadSha $repo
    $shim = Join-Path $ShimDir 'jq.ps1'
    [IO.File]::WriteAllText($shim, 'if ($args.Count -ne 5 -or $args[0] -ne ''-nre'' -or $args[1] -ne ''--arg'' -or $args[2] -ne ''sha'') { exit 1 }; $args[3]', [Text.UTF8Encoding]::new($false))
    try {
        Set-Mock -RunJson '[{"databaseId":21,"name":"CI","workflowName":"CI","status":"waiting","conclusion":null}]' -ExpectedSha $sha
        [IO.File]::WriteAllText((Join-Path $MockDir 'remote-tip.txt'), $sha)
        $answer = FireExternalBlocker -Cwd $repo -WaitSha $sha
        Check 'CLI waiter reports a needs-approval blocker, never progress' ($answer.Exit -eq 1 -and $answer.Err -eq '' -and $answer.Out -match 'workflow approval required' -and @($answer.Out -split '\r?\n').Count -eq 1) ($answer.Out + $answer.Err)
        $again = FireExternalBlocker -Cwd $repo -WaitSha $sha
        Check 'CLI waiter does not repeat the terminal report' ($again.Exit -eq 3 -and $again.Out -eq '' -and $again.Err -eq '') ($again.Out + $again.Err)

        Set-Mock -RunJson '[{"databaseId":21,"attempt":2,"name":"CI","workflowName":"CI","status":"completed","conclusion":"success"}]' -ExpectedSha $sha
        $recovered = Fire -HookPath $CiHook -Cwd $repo -EventName Stop
        $stateKey = & { . (Join-Path $HooksRoot '_hooklib.ps1'); Get-ShortHash ($repo.ToLowerInvariant() + '|testowner/testrepo-wait-cli') }
        $statePath = Join-Path $env:LOCALAPPDATA ('HookMaker/state/CiStatusCheck-' + $stateKey + '.txt')
        $lines = @(if ([IO.File]::Exists($statePath)) { [IO.File]::ReadAllLines($statePath,[Text.Encoding]::UTF8) })
        Check 'same-SHA rerun after a closed approval wait reports and records green' ($recovered.Exit -eq 0 -and $recovered.Err -eq '' -and $recovered.Out -match 'CI execution verified' -and $recovered.Out -match $sha -and $lines.Count -eq 5 -and $lines[0] -ceq $sha -and $lines[1] -ceq 'verified' -and $lines[3] -ceq 'ci-green') ($recovered.Out + $recovered.Err)
        $repeat = Fire -HookPath $CiHook -Cwd $repo -EventName Stop
        Check 'unchanged same-SHA recovery is not reported twice' ($repeat.Exit -eq 0 -and $repeat.Out -eq '' -and $repeat.Err -eq '') ($repeat.Out + $repeat.Err)

        $moved = New-GitRepo 'wait-moved'; $stale = Get-HeadSha $moved
        [IO.File]::WriteAllText((Join-Path $MockDir 'remote-tip.txt'), ('e' * 40))
        $answer = FireExternalBlocker -Cwd $moved -WaitSha $stale
        Check 'CLI waiter does not certify a moved branch' ($answer.Exit -eq 1 -and $answer.Out -match 'remote tip moved' -and $answer.Out -notmatch 'execution verified') ($answer.Out + $answer.Err)
    }
    finally { [IO.File]::Delete($shim) }
}

function Invoke-CiWaitRegression {
    param([string]$HooksRoot, [string]$Work)
    . (Join-Path $HooksRoot '_hooklib.ps1')
    . (Join-Path $HooksRoot '_ciprovenance.ps1')
    . (Join-Path $HooksRoot 'Ci-Status-Check/_ciwait.ps1')
    $sha = 'a' * 40; $path = Get-CiWaitPath $Work 'owner/repo' $sha
    $start = [DateTime]::UtcNow
    function Test-CiWaitOwner { param($Receipt) return ([int]$Receipt.ownerPid -eq 100) }
    $first = Update-CiWaitReceipt $path $sha continue -Now $start
    $second = Update-CiWaitReceipt $path $sha continue -Now $start.AddSeconds(1)
    Check 'wait reserves one reason-only continuation and keeps its deadline' ($first.Admitted -and -not $second.Admitted -and (ConvertTo-CiUtcTime $first.Receipt.deadlineUtc) -eq (ConvertTo-CiUtcTime $second.Receipt.deadlineUtc))
    $lease = Update-CiWaitReceipt $path $sha claim -OwnerPid 100 -OwnerStartedUtc $start -Now $start
    $competing = Update-CiWaitReceipt $path $sha claim -OwnerPid 101 -OwnerStartedUtc $start -Now $start
    Check 'wait claims a single live owner' ($lease.Admitted -and -not $competing.Admitted -and $competing.Receipt.ownerPid -eq 100)
    $heartbeat = Update-CiWaitReceipt $path $sha heartbeat -OwnerPid 100 -OwnerStartedUtc $start -Now $start.AddSeconds(5)
    Check 'heartbeat updates only the claimant and never extends the deadline' ($heartbeat.Admitted -and (ConvertTo-CiUtcTime $heartbeat.Receipt.heartbeatUtc) -ne (ConvertTo-CiUtcTime $lease.Receipt.heartbeatUtc) -and (ConvertTo-CiUtcTime $heartbeat.Receipt.deadlineUtc) -eq (ConvertTo-CiUtcTime $lease.Receipt.deadlineUtc))
    $closed = Update-CiWaitReceipt $path $sha close -Outcome failed -OwnerPid 100 -OwnerStartedUtc $start -Now $start.AddSeconds(6)
    $repeated = Update-CiWaitReceipt $path $sha close -Outcome success -Now $start.AddSeconds(7)
    Check 'only the first terminal reporter is admitted' ($closed.Admitted -and -not $repeated.Admitted -and $repeated.Receipt.outcome -ceq 'failed')
    $other = Get-CiWaitPath $Work 'owner/repo' ('b' * 40)
    $lost = Update-CiWaitReceipt $other ('b' * 40) claim -OwnerPid 101 -OwnerStartedUtc $start -Now $start
    $lostWake = Update-CiWaitReceipt $other ('b' * 40) observe -Now $start.AddSeconds(1)
    Check 'different SHA is independent; lost owner cannot prove success' ($lost.Admitted -and $lostWake.Admitted -and $lostWake.Receipt.outcome -ceq 'owner-lost')
    $deadlinePath = Get-CiWaitPath $Work 'owner/repo' ('c' * 40)
    $null = Update-CiWaitReceipt $deadlinePath ('c' * 40) continue -Now $start
    $deadline = Update-CiWaitReceipt $deadlinePath ('c' * 40) observe -Now $start.AddMinutes(31)
    Check 'expiry reports once instead of a pass' ($deadline.Admitted -and $deadline.Receipt.outcome -ceq 'deadline')
    $base = [pscustomobject]@{ AllSuccess=$false; PendingRuns=@('a'); FailedRuns=@('b'); InfraRuns=@(); BillingRuns=@(); ApprovalRuns=@(); WorkloadReason='' }
    Check 'partial failures remain pending without terminal output' ((Get-CiWaitOutcome $base) -ceq 'pending')
    $base.ApprovalRuns=@('run 7')
    Check 'explicit workflow approval is a visible blocker' ((Get-CiWaitOutcome $base) -ceq 'approval-required')
    $base.ApprovalRuns=@(); $base.PendingRuns=@()
    Check 'after all jobs finish the batch is failed' ((Get-CiWaitOutcome $base) -ceq 'failed')
    Check 'remote tip movement is unverified even with a green snapshot' ((Get-CiWaitOutcome @{AllSuccess=$true} -MovedTip) -ceq 'tip-moved')
}
