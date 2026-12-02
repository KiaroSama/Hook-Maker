# Test suite for scripts\Update-Fleet.ps1 - the non-interactive fleet updater.
#
# WHAT IT PINS, against the REAL installer and an isolated registry
# (HOOKMAKER_STATE_DIR in the throwaway workspace, the same isolation the
# registry-safety suite uses):
#   * a dry run reports the counts and changes nothing - not a project file,
#     not a registry record;
#   * -OnlyProject limits the run to one project;
#   * a -Marker absent from an otherwise current runtime makes it stale, and a
#     present one does not;
#   * -Apply after a source edit updates exactly the stale registrations, an
#     interrupted -Apply resumes by running again (the killed run's work is
#     not redone), and a further -Apply is a no-op;
#   * a project folder that is gone is reported unreachable, never failed;
#   * -Compare finds one deliberately altered installed file.
#   * a project folder that was renamed and moved is found by the record ids
#     its hooks carry: a dry run announces it, -Apply reinstalls it there and
#     drops the old records; two folders carrying the same ids (a copy) are
#     ambiguous and nothing is written.
#
# Fixture: two standalone hook sources in the workspace (outside any hooks
# root, so only the script and the shared runtime library are installed), three
# throwaway projects, Claude client only. Nothing outside the workspace is
# written; the real registry and the real projects are never read or touched.
#
# Usage:  pwsh -NoLogo -NoProfile -File .\scripts\Test-UpdateFleet.ps1 [-KeepArtifacts]
# Exit code is the number of failed assertions (0 = all passed).

param([switch]$KeepArtifacts)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = $PSScriptRoot
$InstallScript = Join-Path $ScriptRoot 'Install-Hook.ps1'
$Fleet = Join-Path $ScriptRoot 'Update-Fleet.ps1'

. (Join-Path $ScriptRoot '_testlib.ps1')

$script:Pass = 0
$script:Fail = 0

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) { $script:Pass++; Write-Host ('[PASS] ' + $Name) -ForegroundColor Green }
    else {
        $script:Fail++
        Write-Host ('[FAIL] ' + $Name) -ForegroundColor Red
        if ($Detail) { Write-Host ('       ' + $Detail) -ForegroundColor DarkGray }
    }
}

$Work = New-TestWorkspace -Prefix 'hookmaker-updatefleet'
$PwshPath = (Get-Process -Id $PID).Path
$SafeCwd = Join-Path $Work 'safe-cwd'
New-Item -ItemType Directory -Path $SafeCwd -Force | Out-Null
$savedStateDir = $env:HOOKMAKER_STATE_DIR
$savedLogDir = $env:HOOKMAKER_LOG_DIR
$env:HOOKMAKER_STATE_DIR = Join-Path $Work 'state'
$env:HOOKMAKER_LOG_DIR = Join-Path $Work 'logs'
$script:RunIndex = 0
$interrupted = $null

function Invoke-Fleet {
    param([string[]]$Arguments = @())
    $script:RunIndex++
    $log = Join-Path $Work ('fleet-' + $script:RunIndex + '.log')
    $out = Join-Path $Work ('fleet-' + $script:RunIndex + '.out')
    $err = Join-Path $Work ('fleet-' + $script:RunIndex + '.err')
    $proc = Start-BoundedProcess -FilePath $PwshPath -WorkingDirectory $SafeCwd `
        -ArgumentList (@('-NoLogo', '-NoProfile', '-File', $Fleet, '-LogPath', $log, '-ConfigPath', (Join-Path $Work 'sync-hooks.json')) + $Arguments) `
        -RedirectStandardOutput $out -RedirectStandardError $err -TimeoutMs 300000
    $read = { param($p) if (Test-Path -LiteralPath $p) { [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) } else { '' } }
    return [pscustomobject]@{ Exit = $proc.ExitCode; Out = (& $read $out); Err = (& $read $err); Log = (& $read $log) }
}

# 'COUNTS current=4 stale=0 ...' -> hashtable.
function Get-Counts {
    param([string]$Text)
    $counts = @{}
    $line = @($Text -split "`r?`n" | Where-Object { $_ -like 'COUNTS *' }) | Select-Object -Last 1
    if ($null -eq $line) { return $counts }
    foreach ($pair in ($line.Substring(7) -split ' ')) {
        $parts = $pair -split '=', 2
        if ($parts.Count -eq 2) { $counts[$parts[0]] = [int]$parts[1] }
    }
    return $counts
}

function Test-Counts {
    param([hashtable]$Counts, [hashtable]$Expected)
    foreach ($key in $Expected.Keys) {
        if (-not $Counts.ContainsKey($key) -or $Counts[$key] -ne $Expected[$key]) { return $false }
    }
    return $true
}

function Format-Counts { param([hashtable]$Counts) return ((@($Counts.Keys | Sort-Object | ForEach-Object { $_ + '=' + $Counts[$_] })) -join ' ') }

# Every file's path, size, write time and hash, minus the lock files a reader
# legitimately rewrites.
function Get-TreeSnapshot {
    param([string[]]$Roots)
    $lines = foreach ($root in $Roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        Get-ChildItem -LiteralPath $root -Recurse -File -Force |
            Where-Object { $_.Name -notlike '*.lock' -and $_.Name -notlike '*.hookmaker-lock' } |
            ForEach-Object { $_.FullName + '|' + $_.Length + '|' + $_.LastWriteTimeUtc.Ticks + '|' + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
    }
    return ((@($lines) | Sort-Object) -join "`n")
}

function Get-UpdatedLabels {
    param([string]$Log)
    return @([regex]::Matches($Log, '\] updated \| ([^\r\n]+)') | ForEach-Object { $_.Groups[1].Value })
}

try {
    # ---- fixture ---------------------------------------------------------------
    $sourceDir = Join-Path $Work 'sources'
    $alpha = Join-Path $sourceDir 'Fleet-Alpha.ps1'
    $beta = Join-Path $sourceDir 'Fleet-Beta.ps1'
    Write-Utf8 -Path $alpha -Content "exit 0`n"
    Write-Utf8 -Path $beta -Content "exit 0`n"
    $p1 = Join-Path $Work 'fleet one'
    $p2 = Join-Path $Work 'fleet-two'
    $p3 = Join-Path $Work 'fleet-gone'
    foreach ($p in @($p1, $p2, $p3)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
    foreach ($pair in @(@($alpha, $p1), @($alpha, $p2), @($beta, $p1), @($beta, $p2), @($beta, $p3))) {
        & $InstallScript -CustomHook $pair[0] -Events @('Stop') -TargetProject $pair[1] -Clients @('claude') *> $null
    }
    $alphaRuntime = Join-Path $p1 '.claude\hooks\Hook-Maker\Fleet-Alpha\Fleet-Alpha.ps1'
    Check 'fixture: the real installer placed the runtimes' ((Test-Path -LiteralPath $alphaRuntime) -and
        (Test-Path -LiteralPath (Join-Path $p3 '.claude\hooks\Hook-Maker\Fleet-Beta\Fleet-Beta.ps1')))
    Remove-Item -LiteralPath $p3 -Recurse -Force
    $watched = @($p1, $p2, $env:HOOKMAKER_STATE_DIR)

    # ---- dry run: counts, nothing changed --------------------------------------
    $before = Get-TreeSnapshot $watched
    $run = Invoke-Fleet @()
    $counts = Get-Counts $run.Out
    Check 'dry run (the default) reports every registration current and the gone project unreachable' (
        $run.Exit -eq 0 -and (Test-Counts $counts @{ current = 4; stale = 0; 'pending-migration' = 0; unreachable = 1; skipped = 0 })) (
        (Format-Counts $counts) + ' exit=' + $run.Exit + ' ' + $run.Err)
    Check 'dry run changed no project file and no registry record' ((Get-TreeSnapshot $watched) -ceq $before)
    Check 'the log carries one line per registration' (
        ([regex]::Matches($run.Log, '\] ok \| ')).Count -eq 4 -and ([regex]::Matches($run.Log, '\] unreachable \| ')).Count -eq 1) $run.Log

    $run = Invoke-Fleet @('-OnlyProject', 'fleet one')
    $counts = Get-Counts $run.Out
    Check '-OnlyProject limits the run to that project' ($run.Exit -eq 0 -and (Test-Counts $counts @{ current = 2; unreachable = 0 })) (Format-Counts $counts)
    $run = Invoke-Fleet @('-OnlyProject', 'no-such-project')
    Check '-OnlyProject that matches nothing exits 1' ($run.Exit -eq 1) $run.Out

    # ---- markers ---------------------------------------------------------------
    $run = Invoke-Fleet @('-Marker', '_hooklib.ps1')
    Check 'a marker present in every runtime keeps them current' ((Get-Counts $run.Out)['current'] -eq 4) $run.Out
    $run = Invoke-Fleet @('-Marker', ('_hooklib.ps1:NO-SUCH-TEXT-' + [guid]::NewGuid().ToString('N')))
    $counts = Get-Counts $run.Out
    Check 'a marker pattern absent from an otherwise current runtime makes it stale' (
        $run.Exit -eq 0 -and (Test-Counts $counts @{ current = 0; stale = 4 }) -and $run.Out.Contains('marker missing')) (Format-Counts $counts)
    Check 'a marker dry run still changed nothing' ((Get-TreeSnapshot $watched) -ceq $before)

    # ---- source edit -> stale -> interrupted apply -> resume -> no-op ------------
    Write-Utf8 -Path $alpha -Content "# fleet v2`nexit 0`n"
    $before = Get-TreeSnapshot $watched
    $run = Invoke-Fleet @('-WhatIf')
    $counts = Get-Counts $run.Out
    Check 'after a source edit exactly the two registrations of that hook are stale' (
        $run.Exit -eq 0 -and (Test-Counts $counts @{ current = 2; stale = 2 })) (Format-Counts $counts)
    Check '-WhatIf changed nothing' ((Get-TreeSnapshot $watched) -ceq $before)

    $killLog = Join-Path $Work 'fleet-interrupted.log'
    $interrupted = Start-Process -FilePath $PwshPath -WorkingDirectory $SafeCwd -NoNewWindow -PassThru `
        -ArgumentList (ConvertTo-ProcessArgumentString @('-NoLogo', '-NoProfile', '-File', $Fleet, '-Apply', '-LogPath', $killLog)) `
        -RedirectStandardOutput (Join-Path $Work 'fleet-interrupted.out') -RedirectStandardError (Join-Path $Work 'fleet-interrupted.err')
    $deadline = [DateTime]::UtcNow.AddSeconds(240)
    $firstUpdated = @()
    while ([DateTime]::UtcNow -lt $deadline -and -not $interrupted.HasExited) {
        if (Test-Path -LiteralPath $killLog) {
            # Poll with ReadWrite sharing: the child appends to $killLog while running.
            try {
                $fs = [System.IO.File]::Open($killLog, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                try { $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8); try { $firstUpdated = @(Get-UpdatedLabels ($sr.ReadToEnd())) } finally { $sr.Dispose() } } finally { $fs.Dispose() }
            } catch [System.IO.IOException] { }
            if ($firstUpdated.Count -gt 0) { break }
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $interrupted.HasExited) { Stop-Process -Id $interrupted.Id -Force -ErrorAction SilentlyContinue }
    [void]$interrupted.WaitForExit(30000)
    if ($firstUpdated.Count -eq 0 -and (Test-Path -LiteralPath $killLog)) { $firstUpdated = @(Get-UpdatedLabels ([System.IO.File]::ReadAllText($killLog))) }
    Check 'the interrupted run updated one registration before it was killed' ($firstUpdated.Count -ge 1) ([string]($firstUpdated -join ','))

    $run = Invoke-Fleet @('-Apply')
    $resumed = @(Get-UpdatedLabels $run.Log)
    $counts = Get-Counts $run.Out
    Check 'the resumed -Apply succeeds with the gone project unreachable, not failed' ($run.Exit -eq 0 -and $counts['unreachable'] -eq 1) (
        'exit=' + $run.Exit + ' ' + $run.Out + ' ' + $run.Err)
    Check 'the resumed run does not redo what the killed run finished' (
        $firstUpdated.Count -ge 1 -and @($resumed | Where-Object { $firstUpdated -contains $_ }).Count -eq 0) (
        'killed: ' + ($firstUpdated -join ',') + ' resumed: ' + ($resumed -join ','))
    Check 'only the edited hook was ever updated' (@(@($firstUpdated) + @($resumed) | Where-Object { $_ -notlike '*/Fleet-Alpha/*' }).Count -eq 0) (
        (@($firstUpdated) + @($resumed)) -join ',')
    Check 'the edited source reached the runtime' ([System.IO.File]::ReadAllText($alphaRuntime).Contains('fleet v2'))

    $run = Invoke-Fleet @('-Apply')
    $counts = Get-Counts $run.Out
    Check 'a second -Apply is a no-op' (
        $run.Exit -eq 0 -and @(Get-UpdatedLabels $run.Log).Count -eq 0 -and (Test-Counts $counts @{ current = 4; stale = 0 })) (
        (Format-Counts $counts) + ' ' + $run.Out)

    # ---- compare ---------------------------------------------------------------
    $run = Invoke-Fleet @('-Compare')
    Check '-Compare alone on a clean fleet finds nothing and exits 0' (
        $run.Exit -eq 0 -and $run.Out -match 'COMPARE .*registrations=4 .*missing=0 different=0 errors=0 unreachable=1' -and
        -not $run.Out.Contains('COUNTS ')) $run.Out
    $extra = Join-Path $p2 '.claude\hooks\Hook-Maker\Fleet-Alpha\_packagebuild.ps1'
    [IO.File]::WriteAllText($extra, '# retired fixture companion')
    $run = Invoke-Fleet @('-Compare')
    Check 'P2-6 -Compare detects an unexpected managed file with no other drift' (
        $run.Exit -eq 1 -and $run.Out -match 'COMPARE .*missing=0 different=1 ' -and $run.Out.Contains($p2)) $run.Out
    [IO.File]::Delete($extra)
    $altered = Join-Path $p2 '.claude\hooks\Hook-Maker\Fleet-Alpha\Fleet-Alpha.ps1'
    [System.IO.File]::AppendAllText($altered, "# edited in place`n")
    $run = Invoke-Fleet @('-Compare')
    Check '-Compare finds the one altered installed file and names its project' (
        $run.Exit -eq 1 -and $run.Out -match 'COMPARE .*missing=0 different=1 ' -and $run.Out.Contains($p2)) $run.Out

    # ---- a renamed and moved project is found by its record ids and repaired ----
    $p4 = Join-Path $Work 'fleet-four'
    New-Item -ItemType Directory -Path $p4 -Force | Out-Null
    & $InstallScript -CustomHook $beta -Events @('Stop') -TargetProject $p4 -Clients @('claude') *> $null
    $p4Moved = Join-Path $Work 'grouped\fleet four renamed'
    New-Item -ItemType Directory -Path (Split-Path -Parent $p4Moved) -Force | Out-Null
    Move-Item -LiteralPath $p4 -Destination $p4Moved
    $movedSettings = Join-Path $p4Moved '.claude\settings.local.json'
    $settingsBefore = [System.IO.File]::ReadAllText($movedSettings)
    $run = Invoke-Fleet @('-WhatIf')
    Check 'a moved project is announced with its proven new folder' (
        $run.Out.Contains('RELOCATE would move 1 record(s): ' + $p4 + ' -> ' + $p4Moved)) $run.Out
    Check 'a dry run moves nothing' ([System.IO.File]::ReadAllText($movedSettings) -ceq $settingsBefore)
    $run = Invoke-Fleet @('-Apply')
    Check '-Apply relocates it' ($run.Exit -eq 0 -and $run.Out.Contains('RELOCATED 1 record(s): ' + $p4 + ' -> ' + $p4Moved)) (
        'exit=' + $run.Exit + ' ' + $run.Out)
    $movedCommands = @()
    foreach ($group in @(([System.IO.File]::ReadAllText($movedSettings) | ConvertFrom-Json).hooks.Stop)) {
        foreach ($handler in @($group.hooks)) { $movedCommands += [string]$handler.command }
    }
    Check 'the moved settings run the hook from the new folder and never the old one' (
        @($movedCommands | Where-Object { $_.Contains($p4Moved + '\') }).Count -eq 1 -and
        @($movedCommands | Where-Object { $_.Contains($p4 + '\') }).Count -eq 0) ($movedCommands -join ' | ')
    $counts = Get-Counts $run.Out
    Check 'only the deleted project stays unreachable' ($counts['unreachable'] -eq 1) (Format-Counts $counts)
    Check 'a Claude-only move asks nothing of Codex' (-not $run.Out.Contains('Codex: open')) $run.Out

    # A per-search deadline must not mutate the default used by the wizard.
    & {
        . (Join-Path $ScriptRoot '_relocatecore.ps1')
        $defaultBudget = $script:RelocateSearchMs
        $search = Find-RelocatedProjectRoot -OldRoot $p4 -RecordIds @('timeout-fixture') -TimeoutMs 0
        Check 'zero per-search budget returns partial without changing the shared default' (
            $search.Partial -and @($search.Candidates).Count -eq 0 -and $script:RelocateSearchMs -eq $defaultBudget)
    }

    # ---- a copied project is ambiguous: nothing is written ----------------------
    $p5 = Join-Path $Work 'fleet-five'
    New-Item -ItemType Directory -Path $p5 -Force | Out-Null
    & $InstallScript -CustomHook $beta -Events @('Stop') -TargetProject $p5 -Clients @('claude') *> $null
    $p5A = Join-Path $Work 'copies\five a'
    $p5B = Join-Path $Work 'copies\five b'
    New-Item -ItemType Directory -Path (Split-Path -Parent $p5A) -Force | Out-Null
    Move-Item -LiteralPath $p5 -Destination $p5A
    Copy-Item -LiteralPath $p5A -Destination $p5B -Recurse
    $copyBefore = Get-TreeSnapshot @($p5A, $p5B)
    $run = Invoke-Fleet @('-Apply')
    Check 'two folders carrying the same record ids are reported ambiguous' ($run.Out.Contains('RELOCATE skipped: ' + $p5)) $run.Out
    Check 'and neither copy is touched' ((Get-TreeSnapshot @($p5A, $p5B)) -ceq $copyBefore)
    Check 'and the record stays unreachable, never failed' ($run.Exit -eq 0 -and (Get-Counts $run.Out)['unreachable'] -eq 2) $run.Out

    # Official managed update on the real UTF8 package, not a hand-patched
    # runtime. Both clients retain exact explicit caps and unrelated settings.
    $utfProject = Join-Path $Work 'utf8 fleet'
    New-Item -ItemType Directory -Path $utfProject -Force | Out-Null
    $utfSource = Join-Path (Split-Path -Parent $ScriptRoot) 'hooks\Utf8-Encoding-Check\Utf8-Encoding-Check.ps1'
    & $InstallScript -CustomHook $utfSource -Events @('SessionStart', 'Stop') -TargetProject $utfProject -Clients @('claude', 'codex') *> $null
    $utfConfigs = @()
    $utfSettings = @()
    foreach ($client in @('claude', 'codex')) {
        $root = Join-Path $utfProject ('.' + $client)
        $runtime = Join-Path $root 'hooks\Hook-Maker\Utf8-Encoding-Check'
        $configPath = Join-Path $runtime '.env'
        Write-Utf8 $configPath "# explicit retained configuration`r`nUTF8_MAX_FILE_KB=4096`r`nUTF8_MAX_FINDINGS=3`r`n"
        $utfConfigs += @{ Path=$configPath; Hash=(Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash }
        $settingsPath = Join-Path $root $(if ($client -eq 'claude') { 'settings.local.json' } else { 'hooks.json' })
        $utfSettings += @{ Path=$settingsPath; Hash=(Get-FileHash -LiteralPath $settingsPath -Algorithm SHA256).Hash }
        [IO.File]::AppendAllText((Join-Path $runtime '_streamvalidation.ps1'), "`r`n# stale helper", [Text.Encoding]::UTF8)
    }
    $run = Invoke-Fleet @('-Apply', '-Compare', '-OnlyProject', 'utf8 fleet')
    Check 'official fleet update repairs both UTF8 client payloads and comparison is exact' (
        $run.Exit -eq 0 -and @(Get-UpdatedLabels $run.Log).Count -eq 2 -and $run.Out -match 'different=0') ($run.Out+$run.Err)
    foreach ($item in $utfConfigs) { Check 'fleet update preserves explicit UTF8 configuration bytes' ((Get-FileHash -LiteralPath $item.Path -Algorithm SHA256).Hash -eq $item.Hash) }
    foreach ($item in $utfSettings) { Check 'fleet update preserves unchanged client registrations/settings bytes' ((Get-FileHash -LiteralPath $item.Path -Algorithm SHA256).Hash -eq $item.Hash) }

    # ---- spec 037: a recorded timeout below the metadata is raised, never lowered
    $tmoProject = Join-Path $Work 'timeout fleet'
    New-Item -ItemType Directory -Path $tmoProject -Force | Out-Null
    $synSource = Join-Path (Split-Path -Parent $ScriptRoot) 'hooks\Synapse-Rules-Check\Synapse-Rules-Check.ps1'
    & $InstallScript -CustomHook $synSource -Events @('SessionStart', 'Stop') -TargetProject $tmoProject -Clients @('claude') -Timeout 10 *> $null
    $run = Invoke-Fleet @('-WhatIf', '-OnlyProject', 'timeout fleet')
    Check 'a recorded 10 s timeout below the 30 s metadata is stale' (
        (Get-Counts $run.Out)['stale'] -eq 1 -and $run.Out.Contains('timeout 10 < 30')) $run.Out
    $run = Invoke-Fleet @('-Apply', '-Compare', '-OnlyProject', 'timeout fleet')
    $tmoValues = @()
    foreach ($group in @(([IO.File]::ReadAllText((Join-Path $tmoProject '.claude\settings.local.json')) | ConvertFrom-Json).hooks.Stop)) {
        foreach ($handler in @($group.hooks)) { $tmoValues += [int]$handler.timeout }
    }
    Check 'fleet -Apply writes the raised timeout and compares clean' (
        $run.Exit -eq 0 -and $tmoValues.Count -ge 1 -and @($tmoValues | Where-Object { $_ -ne 30 }).Count -eq 0 -and $run.Out -match 'different=0') (
        ($tmoValues -join ',') + ' ' + $run.Out + $run.Err)
    $run = Invoke-Fleet @('-WhatIf', '-OnlyProject', 'timeout fleet')
    Check 'after the raise the registration is current' ((Get-Counts $run.Out)['current'] -eq 1) $run.Out

    # Global paths are bound to a disposable HOME before either entry can run.
    $fakeHome = Join-Path $Work 'global-fixture'
    $engineProject = Join-Path $Work 'project-fixture'
    [void][IO.Directory]::CreateDirectory($fakeHome)
    [void][IO.Directory]::CreateDirectory($engineProject)
    $engineConfig = Join-Path $Work 'sync-hooks.json'
    $engineRoute = @{ id = 'fixture'; source = @{ name = 'Fixture source'; root = $fakeHome }; destination = @{ name = 'Fixture project'; root = $engineProject } }
    $engineProfile = @{ id = 'fleet-no-copy'; name = 'Fleet no copy'; enabled = $true; routes = @($engineRoute) }
    Write-Utf8 $engineConfig ((@{ version = 2; profiles = @($engineProfile) }) | ConvertTo-Json -Depth 8)
    $globalFixture = Join-Path $Work 'engine-fixture.ps1'
    Write-Utf8 $globalFixture @'
param($SafeHome,$Project,$Config,$Installer,$Fleet)
Set-Variable -Name HOME -Scope Global -Value $SafeHome -Force
if ($HOME -cne $SafeHome -or -not [IO.Directory]::Exists($HOME)) { throw 'Global test home not isolated.' }
$env:USERPROFILE = $SafeHome
& $Installer -Profile 'fleet-no-copy' -ConfigPath $Config -Events SessionStart -Clients @('claude','codex') *> $null
& $Installer -Profile 'fleet-no-copy' -ConfigPath $Config -Events SessionStart -Clients @('claude','codex') -TargetProject $Project *> $null
foreach ($scope in @($SafeHome,$Project)) {
    foreach ($client in @('.claude','.codex')) {
        $runtime = Join-Path $scope ($client + '\hooks\Hook-Maker\Cross-Project-.ai-Knowledge-Sync')
        if (-not [IO.File]::Exists((Join-Path $runtime '_syncpaths.ps1'))) { throw 'Expected engine test runtime is missing.' }
        [IO.File]::WriteAllText((Join-Path $runtime '_packagebuild.ps1'), '# fixture old build')
        [IO.File]::WriteAllText((Join-Path $runtime '_packageguard.ps1'), '# fixture old guard')
    }
}
& $Fleet -Apply -Compare -ConfigPath $Config
'@
    $fixtureOut = Join-Path $Work 'engine-fixture.out'
    $fixtureErr = Join-Path $Work 'engine-fixture.err'
    $fixture = Start-BoundedProcess -FilePath $PwshPath -WorkingDirectory $SafeCwd -ArgumentList @('-NoProfile','-File',$globalFixture,$fakeHome,$engineProject,$engineConfig,$InstallScript,$Fleet) -RedirectStandardOutput $fixtureOut -RedirectStandardError $fixtureErr -TimeoutMs 300000
    Check 'P2-6 -Apply repairs extras-only engine runtimes in both scopes and clients' ($fixture.ExitCode -eq 0 -and [IO.File]::ReadAllText($fixtureOut) -match 'different=0') ([IO.File]::ReadAllText($fixtureOut) + [IO.File]::ReadAllText($fixtureErr))
    foreach ($scope in @($fakeHome,$engineProject)) {
        foreach ($client in @('.claude','.codex')) {
            $runtime = Join-Path $scope ($client + '\hooks\Hook-Maker\Cross-Project-.ai-Knowledge-Sync')
            Check ('P2-6 replacement removes both copy companions from ' + (Split-Path -Leaf $scope) + '/' + $client) (
                [IO.File]::Exists((Join-Path $runtime '_syncpaths.ps1')) -and -not [IO.File]::Exists((Join-Path $runtime '_packagebuild.ps1')) -and -not [IO.File]::Exists((Join-Path $runtime '_packageguard.ps1')))
        }
    }
}
finally {
    if ($null -ne $interrupted -and -not $interrupted.HasExited) { Stop-Process -Id $interrupted.Id -Force -ErrorAction SilentlyContinue }
    $env:HOOKMAKER_STATE_DIR = $savedStateDir
    $env:HOOKMAKER_LOG_DIR = $savedLogDir
    if (-not $KeepArtifacts) {
        if (-not (Remove-TestWorkspace -Path @($Work))) { $script:Fail++ ; Write-Host '[FAIL] workspace cleanup left files behind' -ForegroundColor Red }
    }
    else { Write-Host ('Artifacts kept: ' + $Work) -ForegroundColor DarkGray }
}

Write-Host ''
Write-Host ('Passed: ' + $script:Pass + '  Failed: ' + $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
exit $script:Fail
