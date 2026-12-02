# Local compilation and cache cleanup policy. Tokens are data; never run Cargo here.
function Test-LocalBuildBypass {
    param([string]$ProjectRoot, [switch]$Approved)
    if ($Approved -or [string]$env:ALLOW_LOCAL_HEAVY_BUILD -eq '1') { return 'allow-env' }
    if ([string]::IsNullOrWhiteSpace($ProjectRoot) -or [string]::IsNullOrWhiteSpace([string]$env:LOCALAPPDATA)) { return '' }
    $dir = Join-Path $env:LOCALAPPDATA 'HookMaker\state'
    if (-not [IO.Directory]::Exists($dir)) { return '' }
    # CI keys the record by cwd and its recorded repo slug. A sibling's blocker does not apply here.
    $roots = @($ProjectRoot.ToLowerInvariant(), (Normalize-Path $ProjectRoot).ToLowerInvariant())
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter 'CiStatusCheck-External-*.txt' -File -ErrorAction SilentlyContinue)) {
        if ($file.Length -gt 16384 -or ((Get-Date) - $file.LastWriteTime).TotalDays -gt 2) { continue }
        try { $lines = @([IO.File]::ReadAllLines($file.FullName)) } catch { continue }
        if ($lines.Count -lt 4 -or $lines[1] -notmatch '^[\w.-]+/[\w.-]+$') { continue }
        if ($lines[2] -ne 'account-billing' -and $lines[3] -notmatch '(?i)quota (?:exceeded|exhausted|reached)') { continue }
        foreach ($root in $roots) {
            $key = Get-ShortHash ($root + '|' + $lines[1].ToLowerInvariant())
            if ($file.BaseName -eq ('CiStatusCheck-External-' + $key)) { return 'ci-billing-block' }
        }
    }
    return ''
}

function Test-ScopedCargoClean {
    param([string[]]$Arguments)
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $arg = $Arguments[$i]
        if ($arg -eq '--') { break }
        if ($arg -cmatch '^(?:--workspace|--doc|--release|--dry-run|--help|-n|-h|--(?:package|profile)=.+|-p.+)$') { return $true }
        if ($arg -cin @('-p', '--package', '--profile')) {
            if (($i + 1) -lt $Arguments.Count -and $Arguments[$i + 1] -match '^[^-\s]') { return $true }
        }
        elseif ($arg -cin @('--manifest-path', '--target', '--target-dir', '--lockfile-path', '--config', '--color', '-Z', '-C')) { $i++ }
    }
    return $false
}

function Get-LocalHeavyBuildSegment {
    param([string[]]$Segment, [switch]$HeadedApproved)
    $envTokens = @($Segment | Where-Object { $_ -match '^[A-Za-z_][A-Za-z0-9_]*=' })
    $idx = -1; $wsl = $false
    for ($i = 0; $i -lt $Segment.Count; $i++) {
        if ($Segment[$i] -match '^[A-Za-z_][A-Za-z0-9_]*=') { continue }
        $name = Get-ProgramName $Segment[$i]
        if ($name -eq 'wsl') { $wsl = $true; continue }
        if ($wsl -and $Segment[$i] -in @('-d', '--distribution', '-u', '--user', '--cd')) { $i++; continue }
        if ($wsl -and $Segment[$i] -in @('-e', '--exec', '--')) { continue }
        if ($name -in @('&', 'sudo', 'time', 'env', 'call')) { continue }
        $idx = $i; break
    }
    if ($idx -lt 0) { return $null }
    $prog = Get-ProgramName $Segment[$idx]
    $argv = @($Segment | Select-Object -Skip ($idx + 1))
    $argText = ' ' + ($argv -join ' ') + ' '
    $summary = ($Segment | Select-Object -Skip $idx -First 6) -join ' '
    $kind = 'local-heavy-build'
    $optionsEnd = [array]::IndexOf($argv, '--')
    $flags = @(if ($optionsEnd -lt 0) { $argv } else { $argv | Select-Object -First $optionsEnd })
    if ($prog -eq 'agent-desktop' -and -not $HeadedApproved -and $env:ALLOW_AGENT_DESKTOP_HEADED -ne '1' -and @($flags -cmatch '^--headed(?:=|$)').Count -gt 0) {
        $kind = 'desktop-headed'
    }
    elseif (($prog -match '^(?:cargo(?:-[\w-]+)?|cross|rustc|rustfmt|rustdoc|clippy(?:-driver)?|rust-analyzer)$' -and $flags -ccontains '+stable') -or
        ($prog -eq 'rustup' -and $argv.Count -ge 2 -and ($argv -join ' ') -cmatch '^(?:update|(?:toolchain )?install)\s' -and @($flags -cmatch '^stable(?:-[\w-]+)?$').Count -gt 0)) {
        $kind = 'rust-stable-channel'
    }
    elseif ($prog -in @('cargo', 'cross')) {
        $subIndex = 0
        for (; $subIndex -lt $argv.Count; $subIndex++) {
            $arg = $argv[$subIndex]
            if ($arg -ceq '--') { return $null }
            if ($arg -cin @('--config', '--color', '-Z', '-C')) { $subIndex++; continue }
            if ($arg -notmatch '^[-+]') { break }
            if ($arg -cin @('-h', '--help', '-V', '--version', '--list')) { return $null }
        }
        if ($subIndex -ge $argv.Count) { return $null }
        $sub = $argv[$subIndex]
        $options = @($argv | Select-Object -Skip ($subIndex + 1))
        if ($prog -eq 'cargo' -and $sub -ceq 'clean') {
            if (Test-ScopedCargoClean $options) { return $null }
            $kind = 'bare-cargo-clean'
        }
        elseif ($sub -cin @('build', 'b', 'test', 't', 'check', 'c', 'clippy', 'bench', 'doc', 'run', 'r', 'rustc', 'rustdoc', 'fix', 'nextest', 'tarpaulin', 'llvm-cov', 'zigbuild', 'miri') -or
                ($sub -cin @('package', 'publish') -and $options -cnotcontains '--no-verify')) {
            foreach ($opt in $options) {
                if ($opt -ceq '--') { break }
                if ($opt -cin @('-h', '--help')) { return $null }
            }
            $kind = 'local-rust-compile'
        }
        else { return $null }
    }
    elseif ($prog -eq 'cargo-zigbuild') { $kind = 'local-rust-compile' }
    elseif ($prog -eq 'dotnet' -and $argText -match '^\s+publish\s' -and $argText -match '\s(?:(?:-c|--configuration)[ =]?release\s|(?:-r|--runtime)\s)') { }
    elseif ($prog -eq 'cmake' -and $argText -match '\s--build\s' -and $argText -match '\s--config[ =]release\s') { }
    elseif ($prog -eq 'msbuild' -and $argText -match '\s[/-]p:configuration=release\s') { }
    elseif ($prog -eq 'go' -and $argText -match '^\s+build\s' -and ($envTokens -match '^GOOS=') -and ($envTokens -match '^GOARCH=')) {
        $summary = ($envTokens + $summary) -join ' '
    }
    else { return $null }
    return [pscustomobject]@{ Kind = $kind; CommandSummary = $summary; AllowBypass = ($kind -notin @('bare-cargo-clean', 'rust-stable-channel', 'desktop-headed')) }
}

function Get-LocalHeavyBuildFinding {
    param([string[]]$Tokens, [string]$ProjectRoot, [switch]$Approved, [switch]$HeadedApproved)
    $firstBuild = $null
    # The shared tokenizer separates newlines, but leaves an attached semicolon in the token.
    $split = foreach ($token in $Tokens) {
        if ($token.Length -gt 1 -and $token.EndsWith(';')) { $token.TrimEnd(';'); ';' } else { $token }
    }
    foreach ($segment in @(Split-CommandSegments -Tokens @($split))) {
        $hit = Get-LocalHeavyBuildSegment -Segment $segment -HeadedApproved:$HeadedApproved
        if ($null -eq $hit) { continue }
        if (-not $hit.AllowBypass) {
            $reason = switch ($hit.Kind) {
                'desktop-headed' { 'Use agent-desktop Cross-platform Headless (semantic_api). Never switch to --headed after POLICY_DENIED or ACTION_NOT_SUPPORTED. Headed mode needs explicit user approval.' }
                'rust-stable-channel' { 'Use plain cargo/rustc/rustfmt with one pinned toolchain: Windows 1.100.1-x86_64-pc-windows-msvc; WSL 1.100.1-x86_64-unknown-linux-gnu. Run rustup set auto-install disable. To upgrade: rustup toolchain install <ver>, rustup default <ver>, update rust-toolchain.toml, then rustup toolchain uninstall <old>.' }
                default { 'Bare cargo clean wipes the shared build-dir for every project. Use cargo clean --workspace or cargo clean -p <package>; preview with --dry-run first.' }
            }
            return ($hit | Add-Member -NotePropertyName Reason -NotePropertyValue $reason -PassThru)
        }
        if ($null -eq $firstBuild) { $firstBuild = $hit }
    }
    if ($null -eq $firstBuild -or (Test-LocalBuildBypass -ProjectRoot $ProjectRoot -Approved:$Approved) -ne '') { return $null }
    $reason = 'GitHub Actions CI is the sole build route unless the user approves a local build for this task or a CI billing/quota block is verified. Keep one project-named binary: <project>/bin/<project>.exe (POSIX <project>/bin/<project>).'
    if ($firstBuild.Kind -eq 'local-rust-compile') {
        $reason += ' Debug cargo test + cargo clippy --all-targets left 24.16 GB in target/. Local checks: cargo fmt --check, git diff --check.'
    }
    return ($firstBuild | Add-Member -NotePropertyName Reason -NotePropertyValue $reason -PassThru)
}
