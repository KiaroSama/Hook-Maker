# Synthetic registrations, service bindings and job state: no real service or
# runner commands are reachable from this fixture.
function Invoke-CiRetirementRegression {
    param([string]$HooksRoot)
    . (Join-Path $HooksRoot '_hooklib.ps1')
    . (Join-Path $HooksRoot 'Ci-Status-Check/_ciretirement.ps1')
    $sha='a'*40
    $script:RetirementReads=0
    function Get-CiRemoteTip { param($RepoSlug,$Branch,[switch]$Fresh); if ($Fresh) { return $sha }; return '' }
    function Read-CiWorkloadCollection {
        $script:RetirementReads++
        return [pscustomobject]@{ runners=@(
            [pscustomobject]@{id=10;name='win';status='offline';busy=$false;os='Windows';labels=@([pscustomobject]@{name='self-hosted'})},
            [pscustomobject]@{id=20;name='wsl';status='offline';busy=$false;os='Linux';labels=@([pscustomobject]@{name='self-hosted'})},
            [pscustomobject]@{id=30;name='active';status='online';busy=$true;os='Windows';labels=@([pscustomobject]@{name='self-hosted'})},
            [pscustomobject]@{id=40;name='shared';status='offline';busy=$false;os='Linux';labels=@([pscustomobject]@{name='shared'})},
            [pscustomobject]@{id=50;name='managed';status='offline';busy=$false;os='Linux';labels=@([pscustomobject]@{name='sengi-ubuntu-24.04'})},
            [pscustomobject]@{id=60;name='unclear';status='offline';os='Windows';labels=@([pscustomobject]@{name='self-hosted'})}
        ) }
    }
    function Get-CiLocalRunnerInventory {
        foreach ($candidate in @(
            @{Id=10;Name='win';Os='Windows';Distro='';Service='actions.runner.owner-repo.win';Path='C:\work\.ci-runner-win';Idle=$true;Owned=$true},
            @{Id=20;Name='wsl';Os='Linux';Distro='Ubuntu';Service='actions.runner.owner-repo.wsl.service';Path='/srv/ci/runners/repo';Idle=$true;Owned=$true},
            @{Id=30;Name='active';Os='Windows';Distro='';Service='actions.runner.owner-repo.active';Path='C:\active';Idle=$false;Owned=$true},
            @{Id=40;Name='shared';Os='Linux';Distro='Ubuntu';Service='actions.runner.owner-repo.shared.service';Path='/srv/shared';Idle=$true;Owned=$false},
            @{Id=50;Name='managed';Os='Linux';Distro='Ubuntu';Service='actions.runner.owner-repo.managed.service';Path='/srv/managed';Idle=$true;Owned=$true},
            @{Id=60;Name='unclear';Os='Windows';Distro='';Service='actions.runner.owner-repo.unclear';Path='C:\unclear';Idle=$true;Owned=$true}
        )) { [pscustomobject]$candidate }
    }
    $one=[pscustomobject]@{AllSuccess=$true;PrivateDualProof=$false;Provenance=[pscustomobject]@{sha=$sha;repository='owner/repo'}}
    $both=[pscustomobject]@{AllSuccess=$true;PrivateDualProof=$true;Provenance=$one.Provenance}
    $text=Get-CiRunnerRetirementAdvice -ProjectRoot $HooksRoot -RepoSlug owner/repo -Sha $sha -Snapshot $one
    Check 'one provider does not read retirement inventory' ($text -eq '' -and $script:RetirementReads -eq 0) $text
    $text=Get-CiRunnerRetirementAdvice -ProjectRoot $HooksRoot -RepoSlug owner/repo -Sha ('b'*40) -Snapshot $both
    Check 'wrong SHA does not read retirement inventory' ($text -eq '' -and $script:RetirementReads -eq 0) $text
    $text=Get-CiRunnerRetirementAdvice -ProjectRoot $HooksRoot -RepoSlug owner/repo -Sha $sha -Snapshot $both
    Check 'dual-provider proof lists exact idle Windows and WSL identities only' ($text -match 'ID 10.*actions.runner.owner-repo.win.*\.ci-runner-win.*inactive' -and $text -match 'ID 20.*Ubuntu.*actions.runner.owner-repo.wsl.service.*/srv/ci/runners/repo.*inactive' -and $text -notmatch 'ID (?:30|40|50|60)' -and $text -match 'Confirm.*drain.*deregister.*uninstall.*verify absence' -and $script:RetirementReads -eq 1) $text
}
