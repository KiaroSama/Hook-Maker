# New installations require the complete runtime. Optional loading exists only
# for already-installed legacy copies, not for a damaged current checkout.
# This file describes payloads in memory; it never edits a target installation.

function Get-ManagedRuntimeUserConfigNames {
    param([string]$FriendlyName)
    $names=@('.env')
    if(Get-Variable ManagedRuntimeUserConfigNames -Scope Script -ErrorAction SilentlyContinue){$names=@($script:ManagedRuntimeUserConfigNames)}
    if($FriendlyName-ceq'Ci-Status-Check'){$names+=@('_ci-policy.json','_docs-policy.json')}
    return $names
}
function Assert-RuntimeSourcesAvailable {
    param([string]$ToolRoot, [string[]]$RelativePaths)
    $failures = New-Object 'System.Collections.Generic.List[string]'
    foreach ($relative in $RelativePaths) {
        $handle = $null
        try {
            $path = Join-Path $ToolRoot $relative
            $handle = [IO.File]::Open($path, 'Open', 'Read', 'Read')
            if ($handle.Length -eq 0) { throw 'empty runtime source' }
        }
        catch { [void]$failures.Add($relative) }
        finally { if ($null -ne $handle) { $handle.Dispose() } }
    }
    if ($failures.Count -gt 0) {
        throw ('Runtime source preflight failed. Restore the missing, unreadable or empty required files before installation: ' + ($failures.ToArray() -join ', '))
    }
}

function Add-SharedRuntimeLibraryArtifacts {
    param(
        [Parameter(Mandatory = $true)][string]$ToolRoot,
        [Parameter(Mandatory = $true)][string]$FriendlyName
    )
    $required = @('_hooklib.ps1', '_mcpdisable.ps1', '_stoplib.ps1', '_evidencelib.ps1', '_taskidentity.ps1', '_processtree.ps1', '_deliverylib.ps1', '_scope.ps1', '_manualworkflow.ps1', '_gatereceipts.ps1', '_replylanguage.ps1', '_commandtokens.ps1', '_budgetlib.ps1', '_processlib.ps1', '_repostate.ps1', '_repositoryaccess.ps1', '_repositorytrust.ps1')
    if ($FriendlyName -in @('Ci-Status-Check', 'Test-Completion-Check', 'Docs-Freshness-Check')) { $required += '_ciprovenance.ps1' }
    Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @($required | ForEach-Object { 'hooks/' + $_ })
    # Validate the whole shared set BEFORE contributing even one artifact.
    foreach ($leaf in $required) {
        Add-Artifact (New-PlanArtifact -RelativePath ($FriendlyName + '/' + $leaf) -Kind 'File' -SourcePath (Join-Path $ToolRoot ('hooks/' + $leaf)))
    }
}

function Add-CompanionRuntimeArtifacts {
    param(
        [Parameter(Mandatory = $true)][string]$ToolRoot,
        [Parameter(Mandatory = $true)][string]$FriendlyName
    )
    if ($FriendlyName -ceq 'Ci-Status-Check') {
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @('hooks/Ci-Status-Check/_cipagination.ps1','hooks/Ci-Status-Check/_civisibility.ps1','hooks/Ci-Status-Check/_ciauxiliary.ps1','hooks/Ci-Status-Check/_cigitleaks.ps1','hooks/Ci-Status-Check/_ciprivate.ps1','hooks/Ci-Status-Check/_ciwait.ps1','hooks/Ci-Status-Check/_ciretirement.ps1')
    }
    if ($FriendlyName -ceq 'Test-Run-Guard') {
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @('hooks/Test-Run-Guard/_localconsent.ps1')
    }
    if ($FriendlyName -ceq 'Cloudflare-Deploy') {
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @('hooks/Cloudflare-Deploy/_acknowledgment.ps1')
    }
    if ($FriendlyName -ceq 'Docs-Freshness-Check') {
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @('hooks/Docs-Freshness-Check/_skillmanifests.ps1')
    }
    if ($FriendlyName -ceq 'Github-Baseline-Check') {
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @('hooks/Github-Baseline-Check/_githubabout.ps1')
    }
    if ($FriendlyName -ceq 'Rules-Check') {
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @('hooks/Rules-Check/_typescriptfirst.ps1')
    }
    if ($FriendlyName -ceq 'Cross-Project-.ai-Knowledge-Sync') {
        $syncRoot = 'hooks/Cross-Project-.ai-Knowledge-Sync/'
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @(
            ($syncRoot + '_syncpaths.ps1'), ($syncRoot + '_routelifecycle.ps1'), ($syncRoot + '_scanthrottle.ps1')
        )
    }
    if ($FriendlyName -ceq 'Test-Completion-Check') {
        # Enumeration ships siblings; a missing source cannot declare itself.
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths @(
            'hooks/Test-Completion-Check/_failureadmission.ps1',
            'hooks/Test-Completion-Check/_disposition.ps1',
            'hooks/Test-Completion-Check/_dispositionauthorization.ps1',
            'hooks/Test-Completion-Check/_evidence.ps1',
            'hooks/Test-Completion-Check/_pruning.ps1',
            'hooks/Test-Completion-Check/_runclassify.ps1',
            'hooks/Test-Completion-Check/_audit.ps1'
        )
    }
    if ([string]::Equals($FriendlyName, 'Test-Run-Guard', [StringComparison]::OrdinalIgnoreCase)) {
        # All companions, or none. The runner refuses to start without its siblings
        # rather than run a test it cannot watch, so shipping a partial set would
        # turn every guarded run in that project into an immediate refusal.
        $relatives = @(
            'scripts/Run-Tests-Guarded.ps1',
            'scripts/_guardedtiming.ps1',
            'scripts/_guardedstate.ps1',
            'scripts/_guardedprocess.ps1',
            'scripts/_guardedrepository.ps1'
        )
        Assert-RuntimeSourcesAvailable -ToolRoot $ToolRoot -RelativePaths ($relatives + @('hooks/_processtree.ps1','hooks/_processlib.ps1','hooks/_repositoryaccess.ps1','hooks/_repositorytrust.ps1'))
        Add-Artifact (New-PlanArtifact -RelativePath ($FriendlyName + '/scripts/_processtree.ps1') -Kind 'File' -SourcePath (Join-Path $ToolRoot 'hooks/_processtree.ps1'))
        foreach ($leaf in @('_processlib.ps1', '_repositoryaccess.ps1', '_repositorytrust.ps1')) {
            Add-Artifact (New-PlanArtifact -RelativePath ($FriendlyName + '/scripts/' + $leaf) -Kind 'File' -SourcePath (Join-Path $ToolRoot ('hooks/' + $leaf)))
        }
        foreach ($relative in $relatives) {
            Add-Artifact (New-PlanArtifact -RelativePath ($FriendlyName + '/' + $relative) -Kind 'File' -SourcePath (Join-Path $ToolRoot $relative))
        }
    }
}
