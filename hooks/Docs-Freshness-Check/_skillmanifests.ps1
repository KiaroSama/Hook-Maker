# Manifest parity is a publish requirement, independent of the docs receipt.
function Get-SkillManifestDetails {
    param([string]$Root)
    if (-not [IO.File]::Exists((Join-Path $Root 'SKILL.md'))) {
        $skills = Join-Path $Root 'skills'
        if (-not [IO.Directory]::Exists($skills)) { return }
        $found = $false
        foreach ($dir in (Get-ChildItem -LiteralPath $skills -Directory -Force -ErrorAction SilentlyContinue)) {
            if ([IO.File]::Exists((Join-Path $dir.FullName 'SKILL.md'))) { $found = $true; break }
        }
        if (-not $found) { return }
    }

    $required = @('.claude-plugin/plugin.json', '.claude-plugin/marketplace.json', '.cursor-plugin/plugin.json',
        '.codex-plugin/plugin.json', '.antigravity-plugin/plugin.json', '.agents/plugins/marketplace.json')
    $problems = New-Object 'System.Collections.Generic.List[string]'
    $versions = [ordered]@{}
    foreach ($relative in ($required + 'package.json')) {
        $path = Join-Path $Root $relative
        if (-not [IO.File]::Exists($path)) {
            if ($relative -ne 'package.json') { [void]$problems.Add($relative + ' missing') }
            continue
        }
        try {
            $raw = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false, $true))
            if ($raw -notmatch '^\s*\{') { throw 'Expected a JSON object' }
            $manifest = $raw | ConvertFrom-Json -ErrorAction Stop
        }
        catch { [void]$problems.Add($relative + ' invalid JSON'); continue }

        $fields = [ordered]@{ version = Get-Field $manifest 'version' }
        if ($relative.EndsWith('/marketplace.json')) {
            $plugins = @(Get-Field $manifest 'plugins')
            for ($i = 0; $i -lt $plugins.Count; $i++) {
                $version = Get-Field $plugins[$i] 'version'
                if ($null -ne $version) { $fields['plugins[' + $i + '].version'] = $version }
            }
        }
        $hasVersion = $false
        foreach ($field in $fields.Keys) {
            $version = $fields[$field]
            if ($version -is [string] -and -not [string]::IsNullOrWhiteSpace($version)) {
                $versions[$relative + ':' + $field] = $version
                $hasVersion = $true
            }
            elseif ($null -ne $version) { [void]$problems.Add($relative + ':' + $field + ' invalid version') }
        }
        if ($relative.EndsWith('/marketplace.json')) {
            $metadataVersion = Get-Field (Get-Field $manifest 'metadata') 'version'
            if ($metadataVersion -is [string] -and -not [string]::IsNullOrWhiteSpace($metadataVersion)) {
                $versions[$relative + ':metadata.version'] = $metadataVersion
                $hasVersion = $true
            }
            elseif ($null -ne $metadataVersion) { [void]$problems.Add($relative + ':metadata.version invalid version') }
        }
        if (-not $hasVersion) { [void]$problems.Add($relative + ' missing version') }
    }

    $cargo = Join-Path $Root 'Cargo.toml'
    if ([IO.File]::Exists($cargo)) {
        try {
            $toml = [IO.File]::ReadAllText($cargo, [Text.UTF8Encoding]::new($false, $true))
            $package = [regex]::Match($toml, '(?ms)^\s*\[(?:workspace\.)?package\][ \t]*(?:#[^\r\n]*)?\r?$\n(?<body>.*?)(?=^[ \t]*\[|\z)').Groups['body'].Value
            $version = [regex]::Match($package, '(?m)^[ \t]*version[ \t]*=[ \t]*(?<quote>["''])(?<value>[^"''\r\n]+)\k<quote>[ \t]*(?:#[^\r\n]*)?\r?$').Groups['value'].Value
            if (-not [string]::IsNullOrWhiteSpace($version)) { $versions['Cargo.toml:[package].version'] = $version }
            elseif ($package -ne '' -or $toml -notmatch '(?m)^\s*\[workspace\][ \t]*(?:#[^\r\n]*)?\r?$') { [void]$problems.Add('Cargo.toml missing [package] version') }
        }
        catch { [void]$problems.Add('Cargo.toml unreadable') }
    }
    if (@($versions.Values | Sort-Object -CaseSensitive -Unique).Count -gt 1) {
        $details = foreach ($field in $versions.Keys) { $field + '=' + $versions[$field] }
        [void]$problems.Add('Version mismatch: ' + ($details -join ', '))
    }
    return $problems.ToArray()
}

function Test-GitTagCreation {
    param([string[]]$Arguments)
    $options = $true
    $hasName = $false
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $arg = $Arguments[$i]
        if ($options -and $arg -ceq '--') { $options = $false; continue }
        if (-not $options -or -not $arg.StartsWith('-')) { $hasName = $true; continue }
        if ($arg -cmatch '^(--(?:list|verify|delete|help|contains|no-contains|merged|no-merged|points-at|sort|format|column|no-column)(?:=|$)|-[ldvh])') { return $false }
        if ($arg -cin @('-m', '-F', '-u', '--message', '--file', '--local-user', '--trailer')) { $i++ }
        elseif ($arg -cmatch '^-[asfin]*[mFu]$') { $i++ }
    }
    return $hasName
}
