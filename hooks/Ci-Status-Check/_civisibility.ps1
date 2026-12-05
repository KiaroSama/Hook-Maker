# A repo slug or local .git configuration does not establish visibility.
function Get-CiRepositoryVisibility {
    param([string]$RepoSlug)
    if ($RepoSlug -cnotmatch '^[\w.-]+/[\w.-]+$') { return 'unknown' }
    $repo = Read-CiWorkloadApi ('repos/' + $RepoSlug)
    if ([string](Get-Field $repo 'full_name') -ine $RepoSlug) { return 'unknown' }
    $visibility = [string](Get-Field $repo 'visibility')
    $private = Get-Field $repo 'private'
    if ($private -isnot [bool]) { return 'unknown' }
    if ($visibility -ceq 'public' -and -not $private) { return 'public' }
    if ($visibility -ceq 'private' -and $private) { return 'private' }
    return 'unknown'
}

function Get-CiCloudRecovery {
    param([string]$RepoSlug)
    switch (Get-CiRepositoryVisibility $RepoSlug) {
        'private' { return 'Operator setup only: sengi.run Linux: install GitHub App, grant repo access, select Ubuntu 24.04. circleci.com Windows: connect repo, set job, bind GitHub result. Ask the operator on failure. No local fallback.' }
        'public' { return 'Use native GitHub-hosted runners only. Check Actions access; Ask the operator on failure. No local fallback.' }
        default { return 'Confirm repo visibility before routing. Ask the operator if inaccessible. No local fallback.' }
    }
}

# REST jobs/steps prove execution only. There is no universal test-case or UI
# API: report that limitation rather than synthesizing coverage from green jobs.
function Get-CiVisibilityReminder {
    param([string]$Sha)
    $message='CI execution verified: '+$Sha+'. Reports/UI UNVERIFIED: global-github-automation-rules.md Section8 FULL before all-test claim. No auto dispatch/upload.'
    return $message
}
function Write-CiVisibilityReminder {
    param($HookInput,[string]$Sha,[string]$StateDirectory,[string]$EventName)
    $key=Get-ShortHash (Normalize-Path ([string](Get-Field $HookInput 'cwd'))).ToLowerInvariant()
    $claim=Invoke-DeliveryClaim -Path (Join-Path $StateDirectory ('CiStatusCheck-Visibility-'+$key+'.claims.json')) -Identity (Get-DeliveryIdentity $HookInput) -Fingerprint $Sha
    if($claim.Admitted){$null=Write-HookResult -EventName $EventName -Kind advisory -Message (Get-CiVisibilityReminder $Sha)}
    elseif(-not$claim.Ok){$null=Write-HookResult -EventName $EventName -Kind advisory -Message ('CI visibility reservation UNVERIFIED; '+(Get-CiVisibilityReminder $Sha))}
}
