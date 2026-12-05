# An exact, review-bound publisher ID is evidence input, never a result.
function Test-CiPrivateWorkloadReview {
    param($Binding, [object[]]$Workflows, [string]$Branch)
    if ($null -eq $Binding -or [string](Get-Field $Binding 'windowsContext') -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_. /():-]{0,199}$' -or
        [string](Get-Field $Binding 'windowsContext') -match '(?i)gitleaks') { return $false }
    $app = [string](Get-Field $Binding 'windowsAppId'); $creator = [string](Get-Field $Binding 'windowsCreatorId')
    $prefix = [string](Get-Field $Binding 'windowsTargetPrefix')
    if (($app -eq '' -and $creator -eq '') -or ($app -ne '' -and $app -cnotmatch '^[1-9][0-9]{0,18}$') -or
        ($creator -eq '' -and $prefix -ne '') -or ($creator -ne '' -and ($creator -cnotmatch '^[1-9][0-9]{0,18}$' -or -not (Test-CiCircleTarget $prefix)))) { return $false }
    $linux = @($Workflows | Where-Object { $_.path -ceq (Get-Field $Binding 'linuxWorkflow') -and $_.branch -ceq $Branch -and $_.event -cin @('push','workflow_dispatch') })
    $scan = @($Workflows | Where-Object { $_.event -ceq 'push' -and $_.branch -ceq $Branch -and $_.path -cmatch '^\.github/workflows/gitleaks\.ya?ml$' })
    if ($linux.Count -ne 1 -or $scan.Count -ne 1 -or $linux[0].path -match '(?i)gitleaks|codeql|semgrep|security|dependabot') { return $false }
    $linuxJobs = @($linux[0].jobs | Where-Object { $_.name -ceq (Get-Field $Binding 'linuxJob') -and -not (Get-Field $_ 'disposition') })
    $scanJobs = @($scan[0].jobs | Where-Object { $_.name -ceq 'Gitleaks secret scan' -and -not (Get-Field $_ 'disposition') })
    $labelProperty = $Binding.PSObject.Properties['linuxLabels']
    $labels = if ($null -ne $labelProperty) { ,$labelProperty.Value } else { $null }
    $group = [string](Get-Field $Binding 'linuxRunnerGroup')
    return ($linuxJobs.Count -eq 1 -and $scanJobs.Count -eq 1 -and $group -cmatch '^[A-Za-z0-9][A-Za-z0-9 _.-]{0,99}$' -and
        $labels -is [array] -and $labels.Count -in 1..16 -and @($labels | Select-Object -Unique).Count -eq $labels.Count -and
        @($labels | Where-Object { $_ -isnot [string] -or $_ -cnotmatch '^[A-Za-z0-9_.-]+$' }).Count -eq 0 -and
        @($labels | Where-Object { $_ -match '(?i)^sengi(?:[._-]|$)' }).Count -gt 0)
}

function Test-CiCircleTarget {
    param([string]$Target, [string]$Prefix = '')
    if ($Target -cnotmatch '^https://(?:app\.)?circleci\.com/[A-Za-z0-9_./-]+/?$' -or $Target -match '/\.\.?(/|$)|//[^/]+//') { return $false }
    if ($Prefix -eq '') { return ($Target.EndsWith('/')) }
    return ($Target.Length -gt $Prefix.Length -and $Target.StartsWith($Prefix,[StringComparison]::Ordinal))
}

# The two REST streams identify different issuers; a matching display name alone
# is never proof. If both trusted streams exist, neither may contradict the other.
function Get-CiCircleObservation {
    param($Binding, [object[]]$Checks, [object[]]$Statuses, [string]$Sha)
    $context = [string](Get-Field $Binding 'windowsContext')
    $app = [string](Get-Field $Binding 'windowsAppId')
    $creator = [string](Get-Field $Binding 'windowsCreatorId')
    $prefix = [string](Get-Field $Binding 'windowsTargetPrefix')
    $rows = New-Object 'Collections.Generic.List[object]'
    foreach ($check in @($Checks | Where-Object { (Get-Field $_ 'name') -ceq $context })) {
        if ($app -eq '' -or [string](Get-Field (Get-Field $check 'app') 'id') -cne $app -or (Get-Field $check 'head_sha') -cne $Sha) { return @{ State='unverified' } }
        $state = if ($check.status -ceq 'completed') { [string](Get-Field $check 'conclusion') } else { 'pending' }
        $rows.Add(@{ Kind='check'; State=$state; Time=(Get-Field $check 'completed_at') })
    }
    foreach ($status in @($Statuses | Where-Object { (Get-Field $_ 'context') -ceq $context })) {
        if ($creator -eq '' -or [string](Get-Field (Get-Field $status 'creator') 'id') -cne $creator -or
            -not (Test-CiCircleTarget ([string](Get-Field $status 'target_url')) $prefix)) { return @{ State='unverified' } }
        $rows.Add(@{ Kind='status'; State=[string](Get-Field $status 'state'); Time=(Get-Field $status 'updated_at') })
    }
    if (@($rows | Where-Object { $_.Kind -eq 'check' }).Count -gt 1 -or @($rows | Where-Object { $_.Kind -eq 'status' }).Count -gt 1) { return @{ State='unverified' } }
    if ($rows.Count -eq 0 -or @($rows | Where-Object { $_.State -ceq 'pending' }).Count -gt 0) { return @{ State='pending' } }
    $oldest = [DateTimeOffset]::MaxValue
    foreach ($row in $rows) {
        if ($row.State -cin @('cancelled','timed_out','stale','error','startup_failure')) { return @{ State='unverified' } }
        if ($row.State -cne 'success') { return @{ State='failed' } }
        $time = ConvertTo-CiUtcTime $row.Time
        if ($null -eq $time -or $time -gt [DateTimeOffset]::UtcNow) { return @{ State='unverified' } }
        if ($time -lt $oldest) { $oldest = $time }
    }
    return @{ State='success'; CompletedUtc=$oldest }
}

function Test-CiSengiJob {
    param($Binding, $Job)
    $labels = @(Get-Field $Job 'labels')
    $expected = @(Get-Field $Binding 'linuxLabels')
    return ($labels.Count -eq $expected.Count -and @($labels | Select-Object -Unique).Count -eq $labels.Count -and
        @($labels | Where-Object { $expected -cnotcontains $_ }).Count -eq 0 -and
        [string](Get-Field $Job 'runner_group_name') -ceq [string](Get-Field $Binding 'linuxRunnerGroup'))
}

function Get-CiRemoteTip {
    param([string]$RepoSlug, [string]$Branch, [switch]$Fresh)
    if ($RepoSlug -cnotmatch '^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$' -or $Branch -cnotmatch '^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*$' -or $Branch -match '(?:^|/)\.{1,2}(?:/|$)') { return '' }
    $endpoint = 'repos/' + $RepoSlug + '/branches/' + $Branch
    if ($Fresh) {
        $answer = @(Invoke-GhBounded -ArgumentList @('api',$endpoint,'--jq','.commit.sha'))
        if ($LASTEXITCODE -ne 0 -or $answer.Count -ne 1) { return '' }
        $tip = [string]$answer[0]
    } else {
        $result = Read-CiWorkloadApi $endpoint
        $tip = [string](Get-Field (Get-Field $result 'commit') 'sha')
    }
    if ($tip -cmatch '^[a-f0-9]{40}$') { return $tip }
    return ''
}
