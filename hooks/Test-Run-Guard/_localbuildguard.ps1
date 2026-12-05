# Local CI and cache cleanup policy. Inspect command tokens without executing them.
function Get-LocalCiOperation {
    param([string]$Program, [string[]]$Arguments, [string[]]$Tokens, [string[]]$ExtraFragments)
    if ($Program -eq 'act' -or ($Program -eq 'circleci' -and ($Arguments -join ' ') -match '^local (?:execute|run)\b') -or $Program -match '^(?:run-ci|invoke-ci)\.ps1$') { return 'ci' }
    if ($Program -in @('pwsh','powershell')) {
        $file = [Array]::IndexOf($Arguments,'-File')
        if ($file -lt 0) { $file = [Array]::IndexOf($Arguments,'-file') }
        if ($file -ge 0 -and $file + 1 -lt $Arguments.Count -and (Get-ProgramName $Arguments[$file+1]) -match '^(?:run-ci|invoke-ci)\.ps1$') { return 'ci' }
    }
    if ((Test-SegmentIsGuarded $Tokens) -or $null -ne (Get-RecognizedTestCommand -Tokens $Tokens -ExtraFragments @($ExtraFragments | Where-Object { $_ }))) { return 'test' }
    if ($Program -in @('ctest', 'vstest', 'tox', 'nox', 'nose2', 'vitest') -or ($Program -match '^(?:python(?:[23](?:\.\d+)?)?|py)$' -and ($Arguments -join ' ') -match '(?:^| )-m (?:unittest|pytest|tox|nox)\b')) { return 'test' }
    $verbs = @($Arguments | Where-Object { $_ -notmatch '^-' })
    $verb = if ($verbs.Count -gt 0) { $verbs[0] } else { '' }
    if ($Program -in @('npm', 'pnpm', 'yarn', 'bun') -and $verb -in @('run', 'run-script', 'exec', 'dlx', 'x') -and $verbs.Count -gt 1) { $verb = $verbs[1] }
    if ($Program -in @('npm','pnpm','yarn','bun','npx','deno','dotnet','go','mvn','mvnw','gradle','gradlew','flutter','swift','make','just','task') -and $verb -match '^(?:test(?::.+)?|check|verify|integrationTest|vet|jest|vitest|pytest)$') { return 'test' }
    if (($Program -in @('npm','pnpm','yarn','bun','npx','deno','dotnet','go','mvn','mvnw','gradle','gradlew','flutter','swift','make','just','task') -and $verb -match '^(?:build(?::.+)?|publish|pack|package|assemble|compile)$') -or
        ($Program -in @('go','mvn','mvnw') -and $verb -eq 'install') -or ($Program -eq 'make' -and $verb -eq 'install') -or
        $Program -in @('msbuild','ninja','tsc','webpack','rustc','rustdoc','clippy-driver') -or
        ($Program -eq 'vite' -and $verb -eq 'build') -or
        ($Program -in @('docker','podman') -and ($Arguments -join ' ') -match '^(?:(?:image|buildx|compose) )?build\b') -or
        ($Program -eq 'cmake' -and $Arguments -contains '--build') -or
        ($Program -match '^(?:python(?:[23](?:\.\d+)?)?|py)$' -and ($Arguments -join ' ') -match '(?:^| )-m build\b')) { return 'build' }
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
    param([string[]]$Segment, [switch]$HeadedApproved, [string[]]$ExtraFragments, [int]$Depth = 0)
    $idx = -1; $wsl = $false
    $scoped = $true
    for ($i = 0; $i -lt $Segment.Count; $i++) {
        if ($Segment[$i] -match '^[A-Za-z_][A-Za-z0-9_]*=') {
            $assignment = $Segment[$i]
            while (($assignment.Split('"').Count % 2 -eq 0 -or $assignment.Split("'").Count % 2 -eq 0) -and $i + 1 -lt $Segment.Count) {
                $i++; $assignment += ' ' + $Segment[$i]
            }
            continue
        }
        $name = Get-ProgramName $Segment[$i]
        if ($name -eq 'wsl') { $wsl = $true; continue }
        if ($wsl -and $Segment[$i] -in @('-d', '--distribution', '-u', '--user', '--cd')) {
            if ($Segment[$i] -eq '--cd') { $scoped = $false }
            $i++; continue
        }
        if ($wsl -and $Segment[$i] -in @('-e', '--exec', '--')) { continue }
        if ($name -in @('&','call','sudo','env','doas','nice','time','nohup','stdbuf','command','exec')) { continue }
        $idx = $i; break
    }
    if ($idx -lt 0) { return $null }
    $prog = Get-ProgramName $Segment[$idx]
    $argv = @($Segment | Select-Object -Skip ($idx + 1))
    $summary = $prog
    $kind = 'local-heavy-build'
    $operation = 'build'
    $commandTokens = @($Segment | Select-Object -Skip $idx)
    if (@($argv | Where-Object { $_ -cmatch '^(?:-C|--(?:cwd|directory|prefix|manifest-path|project-dir))(?:=|$)' }).Count -gt 0) { $scoped = $false }
    if ($Depth -lt 3 -and $prog -in $script:ShellPrograms) {
        $option = @($argv | Where-Object { $_ -match '^(?:-command|/c|-l?c|-cl)$' } | Select-Object -First 1)
        if ($option.Count -eq 1) {
            $start = [Array]::IndexOf($argv, $option[0]) + 1
            if ($start -lt $argv.Count) {
                $inner = Split-CommandTokens -Text (Remove-InlineDataBlocks -Text ($argv[$start..($argv.Count - 1)] -join ' '))
                foreach ($part in @(Split-CommandSegments -Tokens @(Expand-SemicolonTokens $inner))) {
                    if (Test-LocalCiContextChange $part) { $scoped = $false }
                    $hits = @(Get-LocalHeavyBuildSegment -Segment $part -HeadedApproved:$HeadedApproved -ExtraFragments $ExtraFragments -Depth ($Depth + 1))
                    foreach ($hit in $hits) { if ($null -ne $hit) { $hit.Scoped = $hit.Scoped -and $scoped; $hit } }
                }
            }
            return
        }
    }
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
            if ($sub -cin @('test', 't', 'nextest', 'tarpaulin', 'llvm-cov', 'bench', 'miri')) { $operation = 'test' }
        }
        else { return $null }
    }
    elseif ($prog -eq 'cargo-zigbuild') { $kind = 'local-rust-compile' }
    else {
        if (@($flags | Where-Object { $_ -cin @('-h','--help','--version') }).Count -gt 0) { return $null }
        $operation = Get-LocalCiOperation -Program $prog -Arguments $argv -Tokens $commandTokens -ExtraFragments $ExtraFragments
        if ($operation -eq '') { return $null }
    }
    return [pscustomobject]@{ Kind = $kind; CommandSummary = $summary; Operation = $operation; Scoped = $scoped; AllowBypass = ($kind -notin @('bare-cargo-clean', 'rust-stable-channel', 'desktop-headed')) }
}

function Test-LocalCiContextChange {
    param([string[]]$Tokens)
    if ($Tokens.Count -eq 0) { return $false }
    $program = Get-ProgramName $Tokens[0]
    return ($program -in @('cd','chdir','pushd','popd','set-location','push-location','pop-location') -or
        @($Tokens | Where-Object { $_ -match '^GIT_(?:DIR|WORK_TREE)=' }).Count -gt 0)
}

function Expand-SemicolonTokens {
    param([string[]]$Tokens)
    # Leave segment arrays to the caller; another pipeline would flatten a lone segment.
    foreach ($token in $Tokens) {
        if ($token.Length -gt 1 -and $token.EndsWith(';')) { $token.TrimEnd(';'); ';' } else { $token }
    }
}

function Get-LocalHeavyBuildFinding {
    param([string[]]$Tokens, [string]$ProjectRoot, $HookInput, [switch]$HeadedApproved, [string[]]$ExtraFragments)
    $firstBuild = $null; $consent = $null
    $scoped = $true
    foreach ($segment in @(Split-CommandSegments -Tokens @(Expand-SemicolonTokens $Tokens))) {
        if (Test-LocalCiContextChange $segment) { $scoped = $false }
        foreach ($hit in @(Get-LocalHeavyBuildSegment -Segment $segment -HeadedApproved:$HeadedApproved -ExtraFragments $ExtraFragments)) {
            if ($null -eq $hit) { continue }
            if (-not $hit.AllowBypass) {
                $reason = switch ($hit.Kind) {
                    'desktop-headed' { 'Use agent-desktop Cross-platform Headless (semantic_api). Never switch to --headed after POLICY_DENIED or ACTION_NOT_SUPPORTED. Headed mode needs explicit user approval.' }
                    'rust-stable-channel' { 'Use plain cargo/rustc/rustfmt with one pinned toolchain: Windows 1.100.1-x86_64-pc-windows-msvc; WSL 1.100.1-x86_64-unknown-linux-gnu. Run rustup set auto-install disable. To upgrade: rustup toolchain install <ver>, rustup default <ver>, update rust-toolchain.toml, then rustup toolchain uninstall <old>.' }
                    default { 'Bare cargo clean wipes the shared build-dir for every project. Use cargo clean --workspace or cargo clean -p <package>; preview with --dry-run first.' }
                }
                return ($hit | Add-Member -NotePropertyName Reason -NotePropertyValue $reason -PassThru)
            }
            if ($null -eq $consent) { $consent = Get-LocalCiConsent -HookInput $HookInput -ProjectRoot $ProjectRoot }
            if ($scoped -and $hit.Scoped -and ($consent -eq 'ci' -or $consent -eq $hit.Operation)) { continue }
            if ($null -eq $firstBuild) { $firstBuild = $hit }
        }
    }
    if ($null -eq $firstBuild) { return $null }
    $reason = 'Local CI, tests and builds require explicit user consent for this task and repository. Use hosted CI; billing/quota grants no consent. Ask the user to submit ::allow-local-ci "<absolute project root>" ' + $firstBuild.Operation + '; run there. Keep one project-named binary: <project>/bin/<project>.exe (POSIX <project>/bin/<project>).'
    if ($firstBuild.Kind -eq 'local-rust-compile') {
        $reason += ' Debug cargo test + cargo clippy --all-targets left 24.16 GB in target/. Local checks: cargo fmt --check, git diff --check.'
    }
    return ($firstBuild | Add-Member -NotePropertyName Reason -NotePropertyValue $reason -PassThru)
}
