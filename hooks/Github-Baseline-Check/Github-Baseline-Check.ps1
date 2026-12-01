# GithubBaselineCheck - before work starts (SessionStart), checks whether a
# GitHub repository has an appropriate .github automation baseline for its
# REAL structure: a CI workflow, dependabot.yml with coverage for every
# detected ecosystem/directory (github-actions included when workflows exist),
# and routes standing security posture through the current ownership/plan rules.
#
# Automation checks use local manifests, lockfiles and workflows. A bounded
# gh query checks About when available. The hook reports concrete gaps
# and leaves the writing to the agent - it never copies a fixed template and
# never overwrites existing automation. The response is scope-aware: ordinary
# gaps are advisory, not authorization for unrelated actions. Standing owned-repo
# development/closure posture follows the current owner, within access/support;
# information-only requests do not authorize fleet/account changes. A confirmed
# unsafe workflow (pull_request_target + untrusted checkout) is called out as
# urgent regardless, though remediation still stays scoped and evidence-based.
#
# Silent when: not a git repo, no GitHub remote, the baseline already covers
# the detected structure, or the same findings were reported within the
# cooldown - EXCEPT for the README badge reminder (_readmebadges.ps1), which is
# owed by every repository, CI or not, remote or not, and is carried through
# each of those exits once per session and README state.
#
# No YAML parser is guaranteed in this environment, so workflow/Dependabot
# inspection stays a deliberate, bounded regex heuristic (Test-HasWorkflowTrigger,
# Test-HasValidationCommand) rather than a full parser - this is intentionally
# lightweight, not a general-purpose static analyzer. `on:` trigger detection
# recognizes block-style, flow-style ([a, b]), bare-value, and block-sequence
# forms, strictly SCOPED to the DIRECT children of the top-level `on:` block
# (only keys/sequence entries at the first-child indentation level) - an
# unrelated same-named key elsewhere in the file (a step's own `push: true`
# input, e.g. docker/build-push-action) or a trigger word nested DEEPER as an
# option (a `push` key under `workflow_dispatch: inputs:`) is never mistaken
# for a trigger.
# Manual-root reachability lives in _manualworkflow.ps1: workflow_dispatch is
# the ordinary CI initiator on all hosts; security-only is a positive narrow subset.
# Conditions/dependencies, cycles, missing children and incomplete reads cannot
# establish the baseline. Validation keywords are heuristic, not execution proof;
# shell comments and nested step inputs never provide validation by themselves.
# There is no full YAML/expression or least-privilege permissions analysis, and
# external-only callers cannot be confirmed. A bare pyproject.toml defaults to
# pip (also Poetry); uv.lock beside it selects uv.
#
# Optional .env next to this script (copy .env.example):
#   COOLDOWN_MINUTES  minimum minutes between identical reports per repo (default 240)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\_hooklib.ps1')
. (Join-Path $PSScriptRoot '..\_scope.ps1')

$hookInput = Read-HookInput
if ($null -eq $hookInput) {
    exit 0
}
$cwd = [string](Get-Field $hookInput 'cwd')
if ([string]::IsNullOrWhiteSpace($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) {
    exit 0
}
$cwd = Resolve-HookProjectRoot -Path $cwd
$budgetPath = Join-Path $PSScriptRoot '..\_budgetlib.ps1'
if (Test-Path -LiteralPath $budgetPath -PathType Leaf) { . $budgetPath; Initialize-HookDeadline -RuntimeDirectory $PSScriptRoot }
$eventName = [string](Get-Field $hookInput 'hook_event_name')
if ([string]::IsNullOrWhiteSpace($eventName)) {
    $eventName = 'SessionStart'
}
if ($eventName -eq 'Stop' -or $eventName -eq 'SubagentStop') {
    exit 0
}

# ---- GitHub repository? ----
if ($null -eq (Get-Command git -ErrorAction SilentlyContinue)) {
    exit 0
}
$inside = Invoke-QuietCommand -FilePath git -ArgumentList @('-C', $cwd, 'rev-parse', '--is-inside-work-tree')
if ($LASTEXITCODE -ne 0 -or [string]$inside -ne 'true') {
    exit 0
}

# ---- README badges: every repository, before the GitHub-only exits ----
. (Join-Path $PSScriptRoot '_readmebadges.ps1')
$badgeNote = ''
try {
    $badgeState = Get-ReadmeBadgeState -ProjectRoot $cwd
    $badgeStateDir = Join-Path $env:LOCALAPPDATA 'HookMaker\state'
    $badgeStatePath = Join-Path $badgeStateDir ('GithubBaselineCheck-badges-' + (Get-ShortHash $cwd.ToLowerInvariant()) + '.txt')
    $badgeKey = Get-ShortHash ([string](Get-Field $hookInput 'session_id') + '|' + [string]$badgeState.Found + '|' + [string]$badgeState.Readable + '|' + [string]$badgeState.Count + '|' + [string]$badgeState.DonateBadge + '|' + [string]$badgeState.DonateSection + '|' + [string]$badgeState.Centred + '|' + (@($badgeState.Format) -join ','))
    $badgeSeen = ''
    if (Test-Path -LiteralPath $badgeStatePath -PathType Leaf) { $badgeSeen = ([System.IO.File]::ReadAllText($badgeStatePath)).Trim() }
    if ($badgeSeen -ne $badgeKey) {
        $badgeNote = Get-ReadmeBadgeNote -State $badgeState
        New-Item -ItemType Directory -Path $badgeStateDir -Force | Out-Null
        [System.IO.File]::WriteAllText($badgeStatePath, $badgeKey)
    }
}
catch { $badgeNote = '' }
# Release build matrix (spec 041): advisory, once per finding set per project.
. (Join-Path $PSScriptRoot '_releasematrix.ps1')
try {
    $matrixNote = Get-ReleaseMatrixNote -ProjectRoot $cwd
    if ($matrixNote -ne '') { $badgeNote = if ([string]::IsNullOrWhiteSpace($badgeNote)) { $matrixNote } else { $badgeNote + "`n`n" + $matrixNote } }
}
catch { }
# Ordinary validation stays manual; positively supported security-only scans do not
# cause an automatic-CI warning. Unknown structures still require source review.
$manualState = Get-ManualWorkflowState $cwd
try {
    $selfHostedLines = @($manualState.AutomaticWorkflows |
        ForEach-Object { '- ' + $_.Name + ': automatic project/unknown trigger: ' + ((@($_.Triggers | Where-Object { $_ -cnotin @('workflow_dispatch','workflow_call') })) -join ', ') })
    if ($selfHostedLines.Count -gt 0) {
        $shPath = Join-Path (Join-Path $env:LOCALAPPDATA 'HookMaker\state') ('GithubBaselineCheck-selfhosted-' + (Get-ShortHash $cwd.ToLowerInvariant()) + '.txt')
        $shKey = Get-ShortHash ([string](Get-Field $hookInput 'session_id') + '|' + ($selfHostedLines -join '|'))
        $shSeen = ''
        if (Test-Path -LiteralPath $shPath -PathType Leaf) { $shSeen = ([System.IO.File]::ReadAllText($shPath)).Trim() }
        if ($shSeen -ne $shKey) {
            $shNote = 'MANUAL CI, all hosts; security-only UNKNOWN: source review.' + "`n" + ($selfHostedLines -join "`n")
            $badgeNote = @(@($badgeNote, $shNote) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n`n"
            New-Item -ItemType Directory -Path (Split-Path -Parent $shPath) -Force | Out-Null
            [System.IO.File]::WriteAllText($shPath, $shKey)
        }
    }
}
catch { }
# Every silent exit below still owes the badge note when one is due.
function Exit-WithBadgeNote {
    if (-not [string]::IsNullOrWhiteSpace($badgeNote)) {
        $null = Write-HookResult -EventName $eventName -Kind 'context' -Message $badgeNote
    }
    exit 0
}

$repository = Get-GitHubRepository -ProjectRoot $cwd
if ($null -eq $repository) { Exit-WithBadgeNote }
$repoSlug = $repository.Repository
# Local inspection cannot establish remote ownership, visibility or service state.
# Route current standing requirements without network, account or upload actions.
$securityKey = 'security-v104|' + [string](Get-Field $hookInput 'session_id') + '|' + $repoSlug
$securityPath = Join-Path $env:LOCALAPPDATA ('HookMaker/state/GithubBaselineCheck-security-' + (Get-ShortHash $cwd.ToLowerInvariant()) + '.txt')
$securitySeen = ''
try { if (Test-Path -LiteralPath $securityPath -PathType Leaf) { $securitySeen = [IO.File]::ReadAllText($securityPath, [Text.Encoding]::UTF8) } } catch { }
if ($securitySeen -cne $securityKey) {
    $message = 'SECURITY: global-github-automation-rules.md Sec12 FULL first: owner/visibility/plan. Public: dependabot[bot], github-advanced-security[bot] (CodeQL), socket-security[bot], semgrep-code-kiarosama, coderabbitai[bot], Gitleaks workflow. Private: dependabot[bot], socket-security[bot], Gitleaks workflow; hosted Semgrep only on Sec12''s nine repos. vercel[bot] and cloudflare-workers-and-pages are deploy apps, not security coverage. Graph/alerts/malware/update PRs distinct. Latest run!=rate-limit/stale/skip. Dispose all bots; CodeRabbit uncovered head only; no duplicates/auto-merge. Free-first, financial consent, privacy. Info-only: no actions.'
    $badgeNote += "`n" + $message
    try { [void][IO.Directory]::CreateDirectory((Split-Path -Parent $securityPath)); [IO.File]::WriteAllText($securityPath, $securityKey, [Text.UTF8Encoding]::new($false)) } catch { }
}

# ---- optional .env ----
$config = Read-HookEnv (Join-Path $PSScriptRoot '.env')
$cooldownMinutes = 240
if ($config.ContainsKey('COOLDOWN_MINUTES')) {
    $parsedSetting = 0; if ([int]::TryParse([string]$config['COOLDOWN_MINUTES'], [ref]$parsedSetting) -and $parsedSetting -ge 0 -and $parsedSetting -le 10080) { $cooldownMinutes = $parsedSetting }
}

# ---- inspect the real project structure (local only, pruned, depth-capped) ----
$manifestMap = @{
    'package.json'     = 'npm'
    'requirements.txt' = 'pip'
    'Pipfile'          = 'pip'
    'go.mod'           = 'gomod'
    'Cargo.toml'       = 'cargo'
    'composer.json'    = 'composer'
    'Gemfile'          = 'bundler'
    'Dockerfile'       = 'docker'
    'pom.xml'          = 'maven'
    'build.gradle'     = 'gradle'
    'build.gradle.kts' = 'gradle'
    'packages.config'  = 'nuget'
}
# pyproject.toml is handled separately (not via $manifestMap): it is shared by
# plain pip/PEP 621 projects, Poetry, AND uv, but only uv has its OWN
# Dependabot package-ecosystem value ('uv') - Poetry has none and is correctly
# reported under 'pip' too. Distinguish by the presence of uv's lockfile.
$sourceExtensions = @('.ps1', '.psm1', '.py', '.js', '.ts', '.jsx', '.tsx', '.mjs', '.cjs', '.cs', '.java', '.go', '.rb', '.php', '.rs', '.c', '.cpp', '.h', '.kt', '.swift')
# The shared base (..\_scope.ps1) plus only what THIS hook needs on top. The
# base carries the four project-owned CI directories: a project that keeps its
# self-hosted runner inside its own root was having the runner's second
# checkout, and the vendored third-party actions under it, read as its own
# source. Nothing this hook excluded before was dropped - see _scope.ps1 for
# why the base is the intersection of the five hooks' lists and not their union.
$excludedDirs = @(Get-HookExcludedDirs -Extra @('logs', '.cross-project-sync', '.github'))

# ecosystems: key "eco|/dir" -> present; sourceCount for manifest-less code repos
$ecosystems = @{}
$sourceCount = 0
$rootFull = (Get-Item -LiteralPath $cwd).FullName.TrimEnd('\', '/')
$discovery = Get-AdvisoryProjectFiles -ProjectRoot $rootFull -ExcludedDirs $excludedDirs
foreach ($file in $discovery.Files) {
    $currentDir = [IO.Path]::GetDirectoryName($file)
            $fileName = Split-Path -Leaf $file
            if ($fileName -eq 'pyproject.toml') {
                $relDir = $currentDir.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
                if ($relDir -eq '') { $relDir = '/' } else { $relDir = '/' + $relDir }
                $pyEco = 'pip'
                if (Test-Path -LiteralPath (Join-Path $currentDir 'uv.lock') -PathType Leaf) { $pyEco = 'uv' }
                $ecosystems[($pyEco + '|' + $relDir)] = $fileName
            }
            elseif ($manifestMap.ContainsKey($fileName)) {
                $relDir = $currentDir.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
                if ($relDir -eq '') { $relDir = '/' } else { $relDir = '/' + $relDir }
                $ecosystems[($manifestMap[$fileName] + '|' + $relDir)] = $fileName
            }
            elseif ([System.IO.Path]::GetExtension($fileName) -in @('.csproj', '.fsproj', '.vbproj', '.sln')) {
                $relDir = $currentDir.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
                if ($relDir -eq '') { $relDir = '/' } else { $relDir = '/' + $relDir }
                $ecosystems[('nuget|' + $relDir)] = $fileName
            }
            elseif ($sourceExtensions -contains [System.IO.Path]::GetExtension($fileName).ToLowerInvariant()) {
                $sourceCount++
            }
}

# Matches a YAML trigger keyword across the shapes real workflows use: a
# block-mapping key (`push:`), a flow-style list on the `on:` line
# (`on: [push, pull_request]`), a bare single value (`on: push`), or a
# block-sequence item (`on:` then `  - push`). Strictly scoped to the
# TOP-LEVEL `on:` block (its own line at column 0, keyword-'d or quoted;
# children indented strictly deeper than it, until indentation drops back)
# so an unrelated key elsewhere in the file - most commonly a step's own
# `push: true`/`push: false` input (e.g. docker/build-push-action) - is never
# mistaken for a trigger. No YAML parser is guaranteed in this environment
# (see README/.ai notes) - this stays a deliberate, bounded regex heuristic
# rather than a full parser.
function Test-HasWorkflowTrigger {
    param([string]$Text, [string[]]$Keywords)
    $union = ($Keywords -join '|')
    $lines = $Text -split '\r?\n'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^(?<indent>\s*)["'']?on["'']?\s*:\s*(?<rest>.*)$') { continue }
        $indent = $Matches['indent'].Length
        if ($indent -ne 0) { continue }    # `on:` is only meaningful at the top level
        $rest = $Matches['rest'].Trim()
        if ($rest -ne '') {
            if ($rest -match ('^\[[^\]]*\b(' + $union + ')\b')) { return $true }             # flow-style list
            if ($rest -match ('^["'']?(' + $union + ')["'']?\s*(#.*)?$')) { return $true }    # bare single value
            continue    # a non-matching inline value - no block children to scan for this "on:"
        }
        # Block-style children of "on:" - but only the DIRECT children (the
        # first child's indentation level). A trigger key/sequence entry must
        # sit exactly at that level; anything deeper (e.g. a `push:` key nested
        # under `workflow_dispatch: inputs:`) is an input/option, not a
        # trigger, and must be ignored. The block ends when indentation drops
        # back to `on:`'s level or shallower.
        $childIndent = -1
        for ($j = $i + 1; $j -lt $lines.Count; $j++) {
            $next = $lines[$j]
            if ($next.Trim() -eq '' -or $next.Trim().StartsWith('#')) { continue }
            $nextIndent = $next.Length - $next.TrimStart(' ').Length
            if ($nextIndent -le $indent) { break }
            if ($childIndent -lt 0) { $childIndent = $nextIndent }
            if ($nextIndent -ne $childIndent) { continue }    # deeper nested key - not a direct trigger
            if ($next -match ('^\s*["'']?(' + $union + ')["'']?\s*:')) { return $true }
            if ($next -match ('^\s*-\s*["'']?(' + $union + ')["'']?\s*$')) { return $true }
        }
    }
    return $false
}

# Whether any `run:`/`uses:` step contains a validation keyword - inline
# (`run: npm test`) or on the following, more-indented lines of a block
# scalar (`run: |` / `run: >` followed by the real shell commands, the most
# common real-world shape). Full-line shell comments are ignored so a keyword
# that appears ONLY in a comment (e.g. `# TODO: run npm test later`) is not
# counted as real validation; a genuine command on a later line still counts.
# A bounded lookahead keeps this a single deterministic pass rather than a
# full YAML/shell parse (no inline-comment stripping, which would need real
# shell parsing).
function Test-HasValidationCommand {
    param([string]$Text)
    $keywordPattern = '(?i)\b(test|lint|typecheck|type-check|build|verify|check)\b'
    $lines = $Text -split '\r?\n'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^(?<indent>\s*)-?\s*(run|uses)\s*:\s*(?<rest>.*)$') { continue }
        $indent = $Matches['indent'].Length
        $rest = $Matches['rest'].TrimEnd()
        $restTrimmed = $rest.TrimStart()
        $isBlockScalar = ($restTrimmed -eq '' -or $restTrimmed -match '^[|>][+-]?\d*\s*$')
        # Inline command value on the run:/uses: line - but not when that value
        # is itself a comment (`run: # TODO test`).
        if (-not $isBlockScalar -and -not $restTrimmed.StartsWith('#') -and $rest -match $keywordPattern) { return $true }
        if ($isBlockScalar) {
            $limit = [Math]::Min($lines.Count, $i + 40)
            for ($j = $i + 1; $j -lt $limit; $j++) {
                $next = $lines[$j]
                if ($next.Trim() -eq '') { continue }
                $nextIndent = $next.Length - $next.TrimStart(' ').Length
                if ($nextIndent -le $indent) { break }    # block scalar ended
                if ($next.TrimStart().StartsWith('#')) { continue }    # full-line shell comment
                if ($next -match $keywordPattern) { return $true }
            }
        }
    }
    return $false
}

# workflows + dependabot config
$workflowsDir = Join-Path $cwd '.github\workflows'
$workflowFiles = @()
if (Test-Path -LiteralPath $workflowsDir -PathType Container) {
    $workflowFiles = @(Get-ChildItem -LiteralPath $workflowsDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.yml', '.yaml') })
}
$dependabotPath = Join-Path $cwd '.github\dependabot.yml'
if (-not (Test-Path -LiteralPath $dependabotPath -PathType Leaf)) {
    $alt = Join-Path $cwd '.github\dependabot.yaml'
    if (Test-Path -LiteralPath $alt -PathType Leaf) { $dependabotPath = $alt } else { $dependabotPath = '' }
}

# required dependabot coverage = detected ecosystems + github-actions when workflows exist
$required = @{}
foreach ($key in $ecosystems.Keys) { $required[$key] = $true }
if ($workflowFiles.Count -gt 0) { $required['github-actions|/'] = $true }

# covered pairs from the existing dependabot config (light block parse)
$covered = @{}
$dependabotMalformed = $false
if ($dependabotPath -ne '') {
    $dependabotText = [System.IO.File]::ReadAllText($dependabotPath)
    if ($dependabotText -notmatch '(?m)^\s*version:\s*["'']?2["'']?\s*$' -or $dependabotText -notmatch '(?m)^\s*updates:\s*$') { $dependabotMalformed = $true }
    $blocks = [regex]::Split($dependabotText, '(?m)^\s*-\s+package-ecosystem:')
    for ($i = 1; $i -lt $blocks.Count; $i++) {
        $block = $blocks[$i]
        $eco = ''
        if ($block -match '^\s*["'']?([a-z-]+)') { $eco = $Matches[1] }
        $dirs = @()
        if ($block -match '(?m)^\s*directory:\s*["'']?([^"''#\r\n]+)') { $dirs += $Matches[1].Trim() }
        $directoriesMatch = [regex]::Match($block, '(?ms)^\s*directories:\s*\r?\n(?<items>(?:\s*-\s*[^\r\n]+\r?\n?)+)')
        if ($directoriesMatch.Success) {
            foreach ($item in [regex]::Matches($directoriesMatch.Groups['items'].Value, '(?m)^\s*-\s*["'']?([^"''#\r\n]+)')) { $dirs += $item.Groups[1].Value.Trim() }
        }
        if ($dirs.Count -eq 0) { $dirs = @('/') }
        foreach ($dir in $dirs) {
            if ($dir -ne '/') { $dir = '/' + $dir.Trim('/') }
            if ($eco -ne '' -and -not $dependabotMalformed) { $covered[($eco + '|' + $dir)] = $true }
        }
    }
}

# ---- findings ----
$findings = @()
if (-not $discovery.Complete) {
    $findings += ('- Discovery PARTIAL: ' + ($discovery.Reasons -join ', ') + '; unvisited ecosystems UNKNOWN.')
}
$hasCode = ($ecosystems.Count -gt 0 -or $sourceCount -ge 3)

# Bounded manual-root reachability is shared with Ci-Status-Check.
# Keep the independent unsafe-pattern checks; neither heuristic proves a run passed.
$workflowInfos = New-Object System.Collections.Generic.List[object]
foreach ($workflow in $workflowFiles) {
    if ($workflow.Length -gt 262144) { continue }
    try { $text = [IO.File]::ReadAllText($workflow.FullName, [Text.UTF8Encoding]::new($false, $true)) }
    catch { continue }
    [void]$workflowInfos.Add([pscustomobject]@{ Name = $workflow.Name; Text = $text; HasValidation = (Test-HasValidationCommand $text) })
}
$workflowProblems = @()
$hasImmediateUnsafeRisk = $false
foreach ($info in $workflowInfos) {
    $text = $info.Text
    if ($text -match '(?im)^\s*continue-on-error:\s*["'']?true["'']?\s*$' -and $info.HasValidation) { $workflowProblems += ($info.Name + ' nonblocking: continue-on-error') }
    if ((Test-HasWorkflowTrigger -Text $text -Keywords @('pull_request_target')) -and $text -match 'actions/checkout' -and $text -match '(?i)(github\.event\.pull_request\.head|head\.sha)') {
        $workflowProblems += ($info.Name + ' pull_request_target + untrusted checkout')
        $hasImmediateUnsafeRisk = $true    # confirmed unsafe workflow, an immediate security risk
    }
}

foreach ($info in $workflowInfos) {
    if (($info.Name -notmatch '(?i)gitleaks') -and ($info.Text -notmatch '(?i)\bgitleaks\b')) { continue }
    if (($info.Text -match '(?m)^ {4}if\s*:') -or ($info.Text -match '(?m)^ {2}push\s*:[^\n]*\n(?: {3,}[^\n]*\n|[ \t\r]*\n)*? {3,}paths(-ignore)?\s*:')) {
        $workflowProblems += ($info.Name + ' push-skip defect: Gitleaks secret scan (push) must run green, never skipped (remove push if:/paths:)')
    }
}

$meaningfulCi = $manualState.Compliant
foreach ($problem in $manualState.Problems) { $workflowProblems += $problem }
if (-not $meaningfulCi -and $hasCode) {
    $detected = @($ecosystems.Keys | Sort-Object | ForEach-Object { $_.Replace('|', ' at ') })
    $detectedText = 'source files only'
    if ($detected.Count -gt 0) { $detectedText = ($detected -join ', ') }
    $findingPrefix = if ($workflowFiles.Count -eq 0) { 'No CI workflow' } else { 'Workflow files exist, but none provides blocking project validation' }
    $findings += ('- ' + $findingPrefix + ': ' + $detectedText + '. Need blocking workflow_dispatch/workflow_call lint/tests/types/build; least privilege.')
}
foreach ($problem in $workflowProblems) { $findings += ('- Unsafe/non-blocking: ' + $problem + '.') }

if ($dependabotPath -eq '') {
    if ($required.Count -gt 0) {
        $needed = @($required.Keys | Sort-Object | ForEach-Object { $_.Replace('|', ' at ') })
        $findings += ('- No .github/dependabot.yml. Need: ' + ($needed -join ', ') + '.')
    }
}
else {
    if ($dependabotMalformed) { $findings += '- dependabot.yml version:2/updates missing or bad; coverage UNKNOWN.' }
    $missing = @()
    foreach ($key in ($required.Keys | Sort-Object)) {
        if (-not $covered.ContainsKey($key)) { $missing += $key.Replace('|', ' at ') }
    }
    if ($missing.Count -gt 0) {
        $findings += ('- dependabot.yml lacks: ' + ($missing -join ', ') + '; preserve existing.')
    }
}

# About is read-only and optional; bot setup and execution remain unverified.
. (Join-Path $PSScriptRoot '_githubabout.ps1')
if ($config['GITHUB_BASELINE_SKIP_GH'] -ne '1') { $findings += @(Get-GitHubAboutGap -Repository $repoSlug) }

if ($findings.Count -eq 0) {
    Exit-WithBadgeNote
}

# ---- fingerprint + cooldown so unchanged findings are not repeated ----
$stateDir = Join-Path $env:LOCALAPPDATA 'HookMaker\state'
$statePath = Join-Path $stateDir ('GithubBaselineCheck-' + (Get-ShortHash ($cwd.ToLowerInvariant() + '|' + $repoSlug.ToLowerInvariant())) + '.txt')
$fingerprint = Get-ShortHash (($findings -join '~'))
if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    try {
        $stateLines = [System.IO.File]::ReadAllLines($statePath)
        if ($stateLines.Count -ge 2 -and $stateLines[0].Trim() -eq $fingerprint) {
            $lastTime = [DateTime]::Parse($stateLines[1].Trim(), [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            if (([DateTime]::UtcNow - $lastTime).TotalMinutes -lt $cooldownMinutes) {
                Exit-WithBadgeNote
            }
        }
    }
    catch { }
}
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
[System.IO.File]::WriteAllLines($statePath, @($fingerprint, [DateTime]::UtcNow.ToString('o')))

$scopeNote = if ($hasImmediateUnsafeRisk) {
    'Urgent: pull_request_target + untrusted checkout; fix confirmed scope only.'
}
else {
    'Owned dev/closure: standing scope; info-only: no actions.'
}
$message = 'GITHUB BASELINE CHECK (' + $repoSlug + '): gaps:' + "`n" +
    ($findings -join "`n") + "`n" +
    $scopeNote + ' BEFORE repair: global-github-automation-rules.md FULL; preserve existing.'
if (-not [string]::IsNullOrWhiteSpace($badgeNote)) { $message += "`n`n" + $badgeNote }
$null = Write-HookResult -EventName $eventName -Kind 'context' -Message $message
exit 0
