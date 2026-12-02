# TypeScript guidance is scoped to first-party JS paths and never a Stop gate.
function Test-TypeScriptFirstPath {
    param([string]$Root, [string]$Path)
    if ($Path -notmatch '\.(?:js|jsx|mjs|cjs)$') { return $false }
    try {
        if (-not [IO.Path]::IsPathRooted($Path)) { $Path = Join-Path $Root $Path }
        if (-not (Test-PathInside -Candidate $Path -Parent $Root)) { return $false }
        $relative = (Normalize-Path $Path).Substring($Root.Length).TrimStart('\', '/')
    }
    catch { return $false }
    return ($relative -notmatch '(?:^|[\\/])(?:dist|build|out|\.next|\.nuxt|\.output|node_modules|coverage|\.svelte-kit|vendor)[\\/]' -and
        $relative -notmatch '\.(?:min|generated|bundle)\.(?:js|jsx|mjs|cjs)$|(?:\.config|(?:^|[\\/])\.(?:eslintrc|prettierrc))\.(?:js|cjs|mjs)$')
}

function Get-TypeScriptFirstAdvice {
    param($HookInput, [string]$Root, [string]$EventName, [string]$StateDirectory, [string]$Client)
    $session = [string](Get-Field $HookInput 'session_id')
    if ([string]::IsNullOrWhiteSpace($session)) { return '' }
    $isWorkspace = $false
    foreach ($file in @('package.json', 'tsconfig.json', 'jsconfig.json', 'deno.json', 'bun.lockb')) {
        if ([IO.File]::Exists((Join-Path $Root $file))) { $isWorkspace = $true; break }
    }
    if (-not $isWorkspace) { return '' }

    $rootPath = Normalize-Path $Root
    $seenPath = Join-Path $StateDirectory ('RulesCheck-typescript-' + (Get-ShortHash $rootPath.ToLowerInvariant()) + '.json')
    $matchesPolicy = $false
    if ($EventName -eq 'PreToolUse') {
        if ((Get-Field $HookInput 'tool_name') -notin @('Write', 'Edit', 'MultiEdit')) { return '' }
        $matchesPolicy = Test-TypeScriptFirstPath -Root $rootPath -Path ([string](Get-Field (Get-Field $HookInput 'tool_input') 'file_path'))
    }
    elseif ($EventName -in @('Stop', 'SubagentStop')) {
        $transcript = Get-EvidenceTranscriptPath -HookInput $HookInput
        $evidence = Get-TranscriptToolEvidence -Path $transcript
        if (-not $evidence.Ok -or $evidence.Partial) { return '' }
        foreach ($entry in $evidence.Events) {
            if ($entry.Kind -eq 'write' -and (Test-TypeScriptFirstPath -Root $rootPath -Path $entry.Value)) { $matchesPolicy = $true; break }
        }
    }
    else {
        $prompt = [string](Get-Field $HookInput 'prompt')
        $matchesPolicy = ($prompt -match '(?is)\b(?:creat\w*|writ\w*|add\w*|implement\w*|generat\w*|sav\w*)\b.{0,160}(?:\b(?:JavaScript|JS)\b|\.(?:js|jsx|mjs|cjs)\b)')
    }
    if (-not $matchesPolicy) { return '' }

    # One claim across the opening, file-tool and closing events in this session.
    $claim = Invoke-DeliveryClaim -Path $seenPath -Identity ($Client + '|' + $session) -Fingerprint 'typescript-first-v105'
    if (-not $claim.Ok -or -not $claim.Admitted) { return '' }
    $advice = 'TypeScript-First Development Policy: first-party JS apps/scripts/tests use TS with "strict": true; no any or @ts-ignore. Compile to optimized JS. Document tooling-required JS exceptions. Rust/Python/other languages are out of scope.'
    return $advice
}
