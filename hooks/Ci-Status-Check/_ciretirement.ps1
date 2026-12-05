# Read-only retirement advice. Registration, local config, physical service
# path and recorded inactivity must agree; names alone cannot prove ownership.
function Test-CiRunnerLocalConfig {
    param($Config, [string]$RepoSlug, [string]$Service)
    $name = [string](Get-Field $Config 'agentName')
    return ($name -cmatch '^[A-Za-z0-9._-]{1,100}$' -and [string](Get-Field $Config 'agentId') -cmatch '^[1-9][0-9]*$' -and
        [string](Get-Field $Config 'gitHubUrl') -ieq ('https://github.com/'+$RepoSlug) -and
        [string](Get-Field $Config 'workFolder') -ceq '_work' -and
        $Service -ceq ('actions.runner.'+$RepoSlug.Replace('/','-')+'.'+$name))
}

function Test-CiRunnerPhysicalPath {
    param([string]$Path, [switch]$File)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.PSIsContainer -eq $File.IsPresent) { return $false }
        while ($null -ne $item) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            $item = if ($item -is [IO.FileInfo]) { $item.Directory } else { $item.Parent }
        }
        return $true
    } catch { return $false }
}

function Get-CiLocalRunnerInventory {
    param([string]$ProjectRoot, [string]$RepoSlug)
    $root = Join-Path $ProjectRoot '.ci-runner-win'
    $config = Join-Path $root '.runner'; $serviceFile = Join-Path $root '.service'; $exe = Join-Path $root 'bin/RunnerService.exe'
    if ((Test-CiRunnerPhysicalPath $config -File) -and (Test-CiRunnerPhysicalPath $serviceFile -File) -and
        (Test-CiRunnerPhysicalPath $exe -File) -and (Test-CiRunnerPhysicalPath (Join-Path $root '_work'))) {
        try {
            $service = ''; $settings = $null
            if ((Get-Item -LiteralPath $serviceFile -ErrorAction Stop).Length -le 512 -and (Get-Item -LiteralPath $config -ErrorAction Stop).Length -le 4096) {
                $service = [IO.File]::ReadAllText($serviceFile,[Text.UTF8Encoding]::new($false,$true)).Trim()
                $settings = Read-JsonFile $config
            }
            if (Test-CiRunnerLocalConfig $settings $RepoSlug $service) {
                $status = Get-Service -Name $service -ErrorAction Stop
                $image = [string](Get-ItemPropertyValue -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\'+$service) -Name ImagePath -ErrorAction Stop)
                $candidates = @(Get-Process -Name 'Runner.*','RunnerService' -ErrorAction SilentlyContinue)
                $unresolved = @($candidates | Where-Object { -not $_.Path -or $_.Path.StartsWith($root + [IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
                if ($status.Name -ceq $service -and $status.Status -eq 'Stopped' -and -not $unresolved -and $image.Trim('"') -ieq $exe) {
                    [pscustomobject]@{ Id=$settings.agentId; Name=$settings.agentName; Os='Windows'; Distro=''; Service=$service; Path=$root; Idle=$true; Owned=$true }
                }
            }
        } catch { }
    }

    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return }
    $root = '/srv/ci/runners/' + $RepoSlug.Split('/')[1].ToLowerInvariant()
    $wslEnv = @{ WSL_UTF8='1' }
    $listing = Invoke-QuietCommand wsl.exe @('--list','--running','--quiet') -TimeoutSeconds 3 -CaptureOutput -Environment $wslEnv
    if ($null -eq $listing -or $listing.ExitCode -ne 0) { return }
    $running = @(($listing.Output -replace [char]0,'') -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -cmatch '^[A-Za-z0-9_.-]+$' })
    if ($running.Count -gt 8) { return }
    foreach ($distro in $running) {
        # Never inspect the default distro or a name absent from the running list.
        $resolved = Invoke-QuietCommand wsl.exe @('-d',$distro,'-e','realpath','-e','--',$root,($root+'/.runner'),($root+'/.service'),($root+'/runsvc.sh'),($root+'/_work')) -TimeoutSeconds 3 -CaptureOutput -Environment $wslEnv
        if ($null -eq $resolved -or $resolved.ExitCode -ne 0 -or ($resolved.Output.Trim() -replace '\r','') -cne (@($root,($root+'/.runner'),($root+'/.service'),($root+'/runsvc.sh'),($root+'/_work')) -join "`n")) { continue }
        $settings = Invoke-QuietCommand wsl.exe @('-d',$distro,'-e','head','-c','4097','--',($root+'/.runner')) -TimeoutSeconds 3 -CaptureOutput -Environment $wslEnv
        $serviceRead = Invoke-QuietCommand wsl.exe @('-d',$distro,'-e','head','-c','513','--',($root+'/.service')) -TimeoutSeconds 3 -CaptureOutput -Environment $wslEnv
        if ($null -eq $settings -or $null -eq $serviceRead -or $settings.ExitCode -ne 0 -or $serviceRead.ExitCode -ne 0 -or $settings.Output.Length -gt 4096 -or $serviceRead.Output.Length -gt 512) { continue }
        try { $settings = $settings.Output | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        $service = $serviceRead.Output.Trim()
        if (-not $service.EndsWith('.service') -or -not (Test-CiRunnerLocalConfig $settings $RepoSlug $service.Substring(0,$service.Length-8))) { continue }
        $unit = Invoke-QuietCommand wsl.exe @('-d',$distro,'-e','systemctl','show','--no-pager','--property=LoadState,ActiveState,MainPID,WorkingDirectory,ExecStart','--',$service) -TimeoutSeconds 3 -CaptureOutput -Environment $wslEnv
        if ($null -eq $unit -or $unit.ExitCode -ne 0 -or $unit.Output.Length -gt 8192) { continue }
        $properties = @{}; foreach ($line in ($unit.Output -split '\r?\n')) { $pair=$line.Split('=',2); if ($pair.Count -eq 2) { $properties[$pair[0]]=$pair[1] } }
        if ($properties.LoadState -cne 'loaded' -or $properties.ActiveState -cne 'inactive' -or $properties.MainPID -cne '0' -or $properties.WorkingDirectory -cne $root -or
            $properties.ExecStart -cnotmatch ('^\{ path='+[regex]::Escape($root+'/runsvc.sh')+' ; argv\[\]='+[regex]::Escape($root+'/runsvc.sh')+' ;')) { continue }
        $processes = Invoke-QuietCommand wsl.exe @('-d',$distro,'-e','pgrep','-f','Runner[.](Worker|Listener)|[r]unsvc[.]sh') -TimeoutSeconds 3 -CaptureOutput -Environment $wslEnv
        if ($null -eq $processes -or $processes.ExitCode -ne 1 -or $processes.Output.Trim() -ne '') { continue }
        [pscustomobject]@{ Id=$settings.agentId; Name=$settings.agentName; Os='Linux'; Distro=$distro; Service=$service; Path=$root; Idle=$true; Owned=$true }
    }
}

function Get-CiRunnerRetirementAdvice {
    param([string]$ProjectRoot, [string]$RepoSlug, [string]$Sha, [string]$Branch, $Snapshot)
    $proof = Get-Field $Snapshot 'Provenance'
    if (-not (Get-Field $Snapshot 'PrivateDualProof') -or -not (Get-Field $Snapshot 'AllSuccess') -or
        (Get-Field $proof 'sha') -cne $Sha -or (Get-Field $proof 'repository') -ine $RepoSlug) { return '' }
    $registrations = Read-CiWorkloadCollection -Endpoint ('repos/'+$RepoSlug+'/actions/runners?per_page=100') -Field runners
    if ($null -eq $registrations -or -not (Get-Field $registrations 'runners')) { return '' }
    $inventory = @(Get-CiLocalRunnerInventory -ProjectRoot $ProjectRoot -RepoSlug $RepoSlug)
    $candidates = @(foreach ($local in $inventory) {
        if (-not $local.Owned -or -not $local.Idle -or @($inventory | Where-Object { $_.Id -eq $local.Id }).Count -ne 1) { continue }
        $matched = @($registrations.runners | Where-Object { $_.id -eq $local.Id -and $_.name -ceq $local.Name -and $_.os -ieq $local.Os })
        if ($matched.Count -ne 1 -or (Get-Field $matched[0] 'busy') -isnot [bool] -or $matched[0].busy -or $matched[0].status -cne 'offline') { continue }
        $labels = @((Get-Field $matched[0] 'labels') | ForEach-Object { [string](Get-Field $_ 'name') })
        if ($labels -notcontains 'self-hosted' -or @($labels | Where-Object { $_ -match '(?i)sengi|circleci|managed|shared|cloud' }).Count -gt 0) { continue }
        $platform = if ($local.Distro -ne '') { 'WSL '+$local.Distro } else { 'Windows' }
        'ID '+$local.Id+' '+$platform+', '+$local.Service+', '+$local.Path+', inactive (offline, no active job)'
    })
    if ($candidates.Count -eq 0 -or (Get-CiRemoteTip $RepoSlug $Branch -Fresh) -cne $Sha) { return '' }
    return (' Retirement candidates: '+($candidates -join '; ')+'. Confirm ownership/scope, drain, deregister, uninstall and verify absence. Leave active, shared, unknown or managed runners alone.')
}
