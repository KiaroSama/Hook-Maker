# Smoke test for the RulesCheck hook and for the per-client install targeting
# of Install-Hook.ps1 (-ClaudeOnly / -CodexOnly / default both).
#
# Fully offline. The hook's environment is isolated per call: USERPROFILE
# points at a fake home (global rules dirs), LOCALAPPDATA at a throwaway state
# dir, and CLAUDE_PROJECT_DIR is explicitly set or removed to simulate the
# Claude vs Codex client (Claude Code exports it on hook processes, Codex does
# not). Payloads are delivered through a real stdin file handle (see
# Test-Engine.ps1 for why pipes are not used).
#
# Usage:  pwsh -NoLogo -NoProfile -File .\scripts\Test-RulesCheck.ps1 [-KeepArtifacts]
# Exit code is the number of failed assertions (0 = all passed).

param([switch]$KeepArtifacts, [switch]$ResearchOnly)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = $PSScriptRoot
$Hook = Join-Path (Split-Path -Parent $ScriptRoot) 'hooks\Rules-Check\Rules-Check.ps1'
$InstallScript = Join-Path $ScriptRoot 'Install-Hook.ps1'
foreach ($required in @($Hook, $InstallScript)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        Write-Host "Required script not found: $required" -ForegroundColor Red
        exit 1
    }
}

$script:Pass = 0
$script:Fail = 0
$script:TestPreviewLength = 300
. (Join-Path $PSScriptRoot '_testlib.ps1')
. (Join-Path $PSScriptRoot '_testfindingpolicy.ps1')
Invoke-FindingPolicyRegression -Root (Split-Path -Parent $PSScriptRoot) -HookName 'Rules-Check'

$Work = New-TestWorkspace -Prefix 'hookmaker-rulestest'
$FakeHome = Join-Path $Work 'home'
$FakeAppData = Join-Path $Work 'appdata'
New-Item -ItemType Directory -Path $Work, $FakeHome, $FakeAppData -Force | Out-Null
Write-Host ("Workspace: $Work") -ForegroundColor DarkGray

$SavedUserProfile = $env:USERPROFILE
$SavedLocalAppData = $env:LOCALAPPDATA
$SavedClaudeDir = $env:CLAUDE_PROJECT_DIR
# Isolates Install-Hook.ps1's install registry away from this real checkout's
# own registry for every in-process & $InstallScript call below.
$SavedHookMakerStateDir = $env:HOOKMAKER_STATE_DIR
$env:HOOKMAKER_STATE_DIR = Join-Path $Work 'state'

# ---- helpers ----
function Fire {
    # $RawStdin intentionally UNTYPED: [string] coerces $null to '' (see LESSON.md).
    param([string]$Cwd, [bool]$Claude = $true, [string]$EventName = 'SessionStart', $RawStdin = $null, [string]$HookArgs = '', [string]$HookPath = $Hook, [string]$Exe = 'pwsh')
    $payload = $RawStdin
    if ($null -eq $payload) {
        $payload = @{ session_id = 't'; cwd = $Cwd; hook_event_name = $EventName } | ConvertTo-Json
    }
    $token = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $inFile = Join-Path $Work ('in-' + $token + '.json')
    $outFile = Join-Path $Work ('out-' + $token + '.txt')
    $errFile = Join-Path $Work ('err-' + $token + '.txt')
    [System.IO.File]::WriteAllText($inFile, $payload, (New-Object System.Text.UTF8Encoding $false))
    if ($Exe -eq 'pwsh') {
        $file = (Get-Process -Id $PID).Path
        $argLine = '-NoLogo -NoProfile -File "' + $HookPath + '"'
    }
    else {
        $file = 'powershell.exe'
        $argLine = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $HookPath + '"'
    }
    if ($HookArgs -ne '') { $argLine += ' ' + $HookArgs }
    # Simulated client + isolated home/state, inherited by the child process.
    $env:USERPROFILE = $FakeHome
    $env:LOCALAPPDATA = $FakeAppData
    if ($Claude) { $env:CLAUDE_PROJECT_DIR = $Cwd } else { Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue }
    try {
        $proc = Start-BoundedProcess -FilePath $file -ArgumentList $argLine -RedirectStandardInput $inFile -RedirectStandardOutput $outFile -RedirectStandardError $errFile -Wait -NoNewWindow -PassThru
    }
    finally {
        $env:USERPROFILE = $SavedUserProfile
        $env:LOCALAPPDATA = $SavedLocalAppData
        if ($null -ne $SavedClaudeDir) { $env:CLAUDE_PROJECT_DIR = $SavedClaudeDir } else { Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue }
    }
    $out = ''
    if (Test-Path -LiteralPath $outFile) { $out = ([System.IO.File]::ReadAllText($outFile)).Trim() }
    $err = ''
    if (Test-Path -LiteralPath $errFile) { $err = ([System.IO.File]::ReadAllText($errFile)).Trim() }
    if ($err -ne '' -and $env:HOOKMAKER_TEST_DEBUG -eq '1') {
        Write-Host ('  [stderr] ' + $err.Split("`n")[0]) -ForegroundColor DarkYellow
    }
    return [pscustomobject]@{ Exit = $proc.ExitCode; Out = $out; Err = $err }
}

function New-RuleFile {
    param([string]$Dir, [string]$Name, [string]$Content = 'rule body')
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) {
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText((Join-Path $Dir $Name), $Content)
}

function New-PromptStdin {
    param([string]$Cwd, [string]$Prompt, [string]$SessionId = 't')
    return @{ session_id = $SessionId; cwd = $Cwd; hook_event_name = 'UserPromptSubmit'; prompt = $Prompt } | ConvertTo-Json
}

# Parses hookSpecificOutput.additionalContext out of a hook's raw JSON stdout;
# '' when the output is empty or not the expected shape.
function Get-AdditionalContext {
    param([string]$RawOut)
    try {
        $doc = $RawOut | ConvertFrom-Json
        if ($null -ne $doc -and $null -ne $doc.PSObject.Properties['hookSpecificOutput']) {
            return [string]$doc.hookSpecificOutput.additionalContext
        }
    }
    catch { }
    return ''
}

try {
    if ($ResearchOnly) {
        $researchProject = Join-Path $Work 'Research'
        [void][IO.Directory]::CreateDirectory($researchProject)
        $r = Fire -Cwd $researchProject -RawStdin (New-PromptStdin $researchProject '::deep-research compare bounded sources' 'research-red')
        Check 'explicit research routes through the real prompt event without a grant' ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match 'global-research-workflows.md' -and $r.Out -match 'citations/claims' -and $r.Out -notmatch '"decision"') $r.Out
        Write-Host ("Passed: $script:Pass  Failed: $script:Fail")
        exit $script:Fail
    }
    # =====================================================================
    Write-Host '--- input handling ---' -ForegroundColor Cyan
    $proj1 = Join-Path $Work 'proj1'; New-Item -ItemType Directory -Path $proj1 -Force | Out-Null
    $r = Fire -Cwd $proj1 -RawStdin ''
    Check 'empty stdin -> silent exit 0' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $proj1 -RawStdin 'not json'
    Check 'garbage stdin -> silent exit 0' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $proj1 -EventName 'Stop'
    Check 'Stop event -> silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # =====================================================================
    Write-Host '--- claude: first run, silence, and change detection ---' -ForegroundColor Cyan
    $r = Fire -Cwd $proj1
    Check 'no rules dirs -> silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    Check 'no rules dirs -> no state written' (-not (Test-Path (Join-Path $FakeAppData 'HookMaker\state')))

    # No real rules or host state are needed for the explicit route.
    $researchProject = Join-Path $Work 'ResearchMatrix'
    [void][IO.Directory]::CreateDirectory($researchProject)
    foreach ($claude in @($true,$false)) {
        $session = 'research-' + $claude
        $prompt = '::deep-research compare bounded sources'
        $r = Fire -Cwd $researchProject -Claude $claude -RawStdin (New-PromptStdin $researchProject $prompt $session)
        Check ('research route on client ' + $claude) ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match 'citations/claims' -and $r.Out -notmatch '"decision"') $r.Out
        $r = Fire -Cwd $researchProject -Claude $claude -RawStdin (New-PromptStdin $researchProject $prompt $session)
        Check ('research unchanged repeat quiet ' + $claude) ($r.Out -eq '') $r.Out
        $r = Fire -Cwd $researchProject -Claude $claude -RawStdin (New-PromptStdin $researchProject ($prompt + ' again') $session)
        Check ('research changed request current ' + $claude) ($r.Out -match '::deep-research:') $r.Out
    }
    $r = Fire -Cwd $researchProject -Exe powershell.exe -RawStdin (New-PromptStdin $researchProject '::deep-research sources' 'research51')
    Check 'research real PS5.1 context with clean stderr' ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match 'global-research-workflows.md') $r.Out
    foreach ($text in @('/deep-research sources','Discuss ::deep-research','"::deep-research"','`::deep-research`',"> ::deep-research", ('```' + "`n::deep-research`n" + '```'),'<tool_result>::deep-research</tool_result>')) {
        $r = Fire -Cwd $researchProject -RawStdin (New-PromptStdin $researchProject $text ('near-' + [guid]::NewGuid().ToString('N')))
        Check ('no explicit route from example ' + $text) ($r.Out -notmatch 'DEEP RESEARCH ROUTE') $r.Out
    }

    $globalClaude = Join-Path $FakeHome '.claude\rules'
    New-RuleFile $globalClaude 'alpha.md'
    New-RuleFile $globalClaude 'beta.md'
    $r = Fire -Cwd $proj1
    Check 'first run -> reports all global rules' ($r.Out -like '*RULES CHECK (claude)*first check*alpha.md*beta.md*') $r.Out
    # JSON output escapes backslashes, so match on the dir with doubled slashes.
    Check 'first run -> names the global dir' ($r.Out -like ('*Global rules (' + $globalClaude.Replace('\', '\\') + ')*')) $r.Out
    $r = Fire -Cwd $proj1
    Check 'unchanged -> silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $proj1 -EventName 'UserPromptSubmit'
    Check 'unchanged (UserPromptSubmit) -> silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    New-RuleFile $globalClaude 'gamma.md'
    $r = Fire -Cwd $proj1
    Check 'added file -> NEW reported once' ($r.Out -like '*NEW:*gamma.md*' -and $r.Out -like '*Route complete registry by task*') $r.Out
    $r = Fire -Cwd $proj1
    Check 'after NEW acknowledged -> silent' ($r.Out -eq '') $r.Out

    (Get-Item (Join-Path $globalClaude 'alpha.md')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(5)
    $r = Fire -Cwd $proj1
    Check 'touched file -> CHANGED reported' ($r.Out -like '*CHANGED:*alpha.md*') $r.Out

    $projRules = Join-Path $proj1 '.claude\rules'
    New-RuleFile $projRules 'local.md'
    $r = Fire -Cwd $proj1
    Check 'project rules dir -> NEW + Project rules section' ($r.Out -like '*NEW:*local.md*' -and $r.Out -like '*Project rules*') $r.Out

    Remove-Item (Join-Path $globalClaude 'beta.md') -Force
    $r = Fire -Cwd $proj1
    Check 'deleted file -> REMOVED reported' ($r.Out -like '*REMOVED:*beta.md*') $r.Out
    $r = Fire -Cwd $proj1
    Check 'stable again -> silent' ($r.Out -eq '') $r.Out

    # State is per project: a second project gets its own first-run report.
    $proj2 = Join-Path $Work 'proj2'; New-Item -ItemType Directory -Path $proj2 -Force | Out-Null
    $r = Fire -Cwd $proj2
    Check 'second project -> its own first-run report' ($r.Out -like '*first check*alpha.md*') $r.Out

    # =====================================================================
    Write-Host '--- codex client ---' -ForegroundColor Cyan
    $r = Fire -Cwd $proj1 -Claude $false
    Check 'codex with no .codex rules -> silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $globalCodex = Join-Path $FakeHome '.codex\rules'
    New-RuleFile $globalCodex 'codex-rule.md'
    $r = Fire -Cwd $proj1 -Claude $false
    Check 'codex first run -> reports codex rules only' ($r.Out -like '*RULES CHECK (codex)*codex-rule.md*' -and $r.Out -notlike '*alpha.md*') $r.Out
    $r = Fire -Cwd $proj1
    Check 'codex state does not disturb claude state' ($r.Out -eq '') $r.Out
    $r = Fire -Cwd $proj2 -Claude $true -HookArgs '-Client codex'
    Check 'explicit -Client codex overrides detection' ($r.Out -like '*RULES CHECK (codex)*codex-rule.md*') $r.Out

    # =====================================================================
    Write-Host '--- .env GLOBAL_RULES_DIR override + 5.1 host ---' -ForegroundColor Cyan
    # Copy the hook so the test's .env never touches the real hook folder.
    # The hook dot-sources ..\_hooklib.ps1, so place the lib one level up.
    $hookCopyDir = Join-Path $Work 'hookcopy'
    New-Item -ItemType Directory -Path $hookCopyDir -Force | Out-Null
    Copy-Item -Path (Join-Path (Split-Path -Parent $Hook) '*.ps1') -Destination $hookCopyDir
    Copy-TestRuntimeLibraries -SourceHookLib (Join-Path (Split-Path -Parent $Hook) '..\_hooklib.ps1') -Destination (Join-Path $Work '_hooklib.ps1')
    $customRules = Join-Path $Work 'customrules'
    New-RuleFile $customRules 'special.md'
    [System.IO.File]::WriteAllText((Join-Path $hookCopyDir '.env'), "GLOBAL_RULES_DIR=$customRules`r`n")
    $proj3 = Join-Path $Work 'proj3'; New-Item -ItemType Directory -Path $proj3 -Force | Out-Null
    $r = Fire -Cwd $proj3 -HookPath (Join-Path $hookCopyDir 'Rules-Check.ps1')
    Check '.env GLOBAL_RULES_DIR override is used' ($r.Out -like '*special.md*' -and $r.Out -notlike '*alpha.md*') $r.Out

    $proj4 = Join-Path $Work 'proj4'; New-Item -ItemType Directory -Path $proj4 -Force | Out-Null
    $r = Fire -Cwd $proj4 -Exe 'powershell.exe'
    Check 'Windows PowerShell 5.1 host works' ($r.Out -like '*RULES CHECK (claude)*alpha.md*') $r.Out

    # =====================================================================
    Write-Host '--- Install-Hook.ps1 client targeting ---' -ForegroundColor Cyan
    $tgtA = Join-Path $Work 'tgt-claude'; New-Item -ItemType Directory -Path $tgtA -Force | Out-Null
    & $InstallScript -CustomHook $Hook -Events @('SessionStart') -TargetProject $tgtA -ClaudeOnly *> $null
    Check '-ClaudeOnly -> settings.local.json written' (Test-Path (Join-Path $tgtA '.claude\settings.local.json'))
    Check '-ClaudeOnly -> no codex hooks.json' (-not (Test-Path (Join-Path $tgtA '.codex\hooks.json')))

    $tgtB = Join-Path $Work 'tgt-codex'; New-Item -ItemType Directory -Path $tgtB -Force | Out-Null
    & $InstallScript -CustomHook $Hook -Events @('SessionStart') -TargetProject $tgtB -CodexOnly *> $null
    Check '-CodexOnly -> codex hooks.json written' (Test-Path (Join-Path $tgtB '.codex\hooks.json'))
    Check '-CodexOnly -> no claude settings' (-not (Test-Path (Join-Path $tgtB '.claude\settings.local.json')))

    $tgtC = Join-Path $Work 'tgt-both'; New-Item -ItemType Directory -Path $tgtC -Force | Out-Null
    & $InstallScript -CustomHook $Hook -Events @('SessionStart') -TargetProject $tgtC *> $null
    $claudeJson = ''
    if (Test-Path (Join-Path $tgtC '.claude\settings.local.json')) { $claudeJson = [System.IO.File]::ReadAllText((Join-Path $tgtC '.claude\settings.local.json')) }
    Check 'default -> both clients written' ($claudeJson -ne '' -and (Test-Path (Join-Path $tgtC '.codex\hooks.json')))
    Check 'installed command points at Rules-Check' ($claudeJson -like '*Rules-Check.ps1*')
    # The copy folder + script use the friendly hyphenated name (Rules-Check).
    Check 'install is self-contained (local runtime copy)' (($claudeJson -like '*hooks\\Hook-Maker\\Rules-Check\\Rules-Check.ps1*') -and (Test-Path (Join-Path $tgtC '.claude\hooks\Hook-Maker\Rules-Check\Rules-Check.ps1')) -and (Test-Path (Join-Path $tgtC '.claude\hooks\Hook-Maker\Rules-Check\_hooklib.ps1')))
    # Re-install must REPLACE the old registration, not duplicate it.
    & $InstallScript -CustomHook $Hook -Events @('SessionStart') -TargetProject $tgtC *> $null
    $claudeJson2 = [System.IO.File]::ReadAllText((Join-Path $tgtC '.claude\settings.local.json'))
    $occurrences = ([regex]::Matches($claudeJson2, 'Rules-Check\.ps1')).Count
    Check 're-install replaces instead of duplicating' ($occurrences -eq 1)
    # The runtime copy must run standalone: fire it with a rules dir present.
    New-RuleFile (Join-Path $FakeHome '.claude\rules') 'copyrun.md'
    $tgtProj = Join-Path $Work 'tgt-run'; New-Item -ItemType Directory -Path $tgtProj -Force | Out-Null
    $r = Fire -Cwd $tgtProj -HookPath (Join-Path $tgtC '.claude\hooks\Hook-Maker\Rules-Check\Rules-Check.ps1')
    Check 'runtime copy runs standalone (dot-source resolves)' ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -like '*copyrun.md*') $r.Out

    # Migration and ownership proof.
    #
    # A registration using the historical TOOL-FOLDER layout
    # (<toolRoot>\hooks\<Name>\<Name>.ps1) is only claimed when the path is
    # rooted under a tool root Hook Maker can PROVE is its own - this
    # installation, or one recorded by an earlier install in the registry.
    # An identical-looking path somewhere else belongs to somebody else and is
    # preserved, because that shape alone is not evidence of ownership.
    $tgtMig = Join-Path $Work 'tgt-mig'; New-Item -ItemType Directory -Path (Join-Path $tgtMig '.claude') -Force | Out-Null
    $provenLegacy = 'powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path (Split-Path -Parent $ScriptRoot) 'hooks\Rules-Check\Rules-Check.ps1') + '"'
    $foreignLegacy = 'powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "D:\SomeoneElsesProject\hooks\Rules-Check\Rules-Check.ps1"'
    $legacyJson = @{ hooks = @{ SessionStart = @(@{ matcher = 'startup|resume|clear|compact'; hooks = @(
        @{ type = 'command'; command = $provenLegacy; timeout = 60 },
        @{ type = 'command'; command = $foreignLegacy; timeout = 60 }) }) } } | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText((Join-Path $tgtMig '.claude\settings.local.json'), $legacyJson, (New-Object System.Text.UTF8Encoding $false))
    & $InstallScript -CustomHook $Hook -Events @('SessionStart') -TargetProject $tgtMig -ClaudeOnly *> $null
    $migJson = [System.IO.File]::ReadAllText((Join-Path $tgtMig '.claude\settings.local.json'))
    Check 'a PROVEN old tool-folder registration is pruned on migration' ($migJson -notmatch [regex]::Escape((Join-Path (Split-Path -Parent $ScriptRoot) 'hooks\Rules-Check\Rules-Check.ps1')))
    Check 'an unprovable same-shape registration is PRESERVED, not deleted' ($migJson -like '*SomeoneElsesProject*')
    # Counted on the INSTALLED RUNTIME PATH, not on the bare string 'Hook-Maker':
    # the repository is itself called Hook-Maker on the CI runner (its checkout
    # path repeats that name), and the test workspace now lives inside the
    # project, so the bare string appears in every fixture path. What
    # "self-contained" means is the project-local runtime, and that is what is
    # counted.
    $selfContainedLeaf = (Join-Path '.claude' (Join-Path 'hooks' (Join-Path 'Hook-Maker' (Join-Path 'Rules-Check' 'Rules-Check.ps1'))))
    $selfContained = [regex]::Escape($selfContainedLeaf.Replace([string][char]92, [string][char]92 + [string][char]92))
    Check 'the new self-contained registration is present exactly once' (([regex]::Matches($migJson, $selfContained)).Count -eq 1) $migJson

    # =====================================================================
    Write-Host '--- E-01: canonical rule routing + UTF-8 guidance (claude) ---' -ForegroundColor Cyan
    $projE1 = Join-Path $Work 'projE1'; New-Item -ItemType Directory -Path $projE1 -Force | Out-Null
    $r = Fire -Cwd $projE1
    # Agent/capability/lifecycle/custody/signing/logo/UI details are routed by
    # the installed client router, never an assumed custom-instructions.md file.
    # Missing routed owners are an explicit dependent-work blocker, not a waiver.
    # Spec 040: only the owners the router routes for THIS task, nothing pre-read.
    Check 'first-run note asks for this task''s routed owners only' (
        $r.Out -match 'RULES CHECK \(claude\): first check; read FULL only the owners the router routes for THIS task; do not pre-read others') $r.Out
    Check 'first-run note no longer names owners to read up front' (
        $r.Out -notmatch 'Canonical registry:' -and $r.Out -notmatch 'task owners (IN )?FULL before work' -and
        $r.Out -notmatch 'global-project-lifecycle-rules\.md') $r.Out
    Check 'claude selects only its own skill policy' (
        $r.Out -match 'active client = claude -> load ONLY skill-policy\.md as the skill policy' -and $r.Out -notmatch 'skill-policy-codex-optimized\.md') $r.Out
    Check 'first run does not invent a version-suffixed file warning' ($r.Out -notmatch 'WARNING: version-suffixed') $r.Out
    Check 'UTF-8 guidance requires strict explicit format' ($r.Out -match 'UTF-8: explicit strict I/O') $r.Out
    Check 'BOM remains a separate decision' ($r.Out -match 'BOM separate') $r.Out
    Check 'encoding exception retains scope, encoding, forcing consumer and compatibility proof' (
        $r.Out -match 'path/scope/encoding/reason/forcing system and compatibility proof') $r.Out
    # A real uploaded-style copy in the rules dir is flagged, not trusted.
    New-RuleFile $globalClaude 'custom-instructions (17).md'
    $r = Fire -Cwd $projE1
    Check 'a version-suffixed rule FILE on disk is flagged as non-canonical' (
        $r.Out -like '*NEW:*custom-instructions (17).md*' -and $r.Out -like '*WARNING: version-suffixed copies, NOT canonical*') $r.Out
    Remove-Item (Join-Path $globalClaude 'custom-instructions (17).md') -Force
    $r = Fire -Cwd $projE1
    Check 'removing the uploaded copy clears the warning (REMOVED reported, no WARNING)' (
        $r.Out -like '*REMOVED:*custom-instructions (17).md*' -and $r.Out -notlike '*WARNING: version-suffixed*') $r.Out

    # =====================================================================
    Write-Host '--- E-01: canonical rule routing (codex) ---' -ForegroundColor Cyan
    $projE1x = Join-Path $Work 'projE1x'; New-Item -ItemType Directory -Path $projE1x -Force | Out-Null
    $r = Fire -Cwd $projE1x -Claude $false
    Check 'codex loads EXACTLY skill-policy-codex-optimized.md and never the claude policy' (
        $r.Out -match 'active client = codex -> load ONLY skill-policy-codex-optimized\.md as the skill policy' -and
        $r.Out -notmatch 'skill-policy\.md') $r.Out

    # =====================================================================
    Write-Host '--- E-01: ::deep-debug codeword gating + guidance ---' -ForegroundColor Cyan
    $projDD = Join-Path $Work 'projDD'; New-Item -ItemType Directory -Path $projDD -Force | Out-Null
    $null = Fire -Cwd $projDD   # consume the first-run baseline report
    $r = Fire -Cwd $projDD -RawStdin (New-PromptStdin -Cwd $projDD -Prompt 'let us deep debug the login flow and deep-debug some more' -SessionId 'dd-s1')
    Check 'ordinary prose "deep debug" does NOT activate the codeword path' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $projDD -RawStdin (New-PromptStdin -Cwd $projDD -Prompt 'run ::deep-debug on the parser' -SessionId 'dd-s1')
    Check 'a standalone ::deep-debug requires complete workflow owners before EVERY bug/phase' (
        ([string](($r.Out | ConvertFrom-Json).hookSpecificOutput.additionalContext)).Contains('BEFORE ::deep-debug read WORKFLOWS.md Deep Debug/skill-policy-deep-debug.md/CODEWORDS.md FULL, EVERY bug/phase') -and
        # The verdict marker is a FIXED token the workflow matches on, so it is
        # delivered verbatim even on an advisory - the advisory vocabulary
        # rewrite must never turn `DEEP DEBUG: BLOCKED` into anything else.
        $r.Out.Contains('# **DEEP DEBUG: COMPLETE** or # **DEEP DEBUG: BLOCKED**') -and
        $r.Out.Contains('bold H1, plain LTR (no RLM/RLI/PDI), exactly two blank lines before and after')) $r.Out
    # Goal/dispositions/integration/recursion live in the full workflow owners;
    # the public reminder proves routing only, never their execution.
    Check 'Ponytail native reference remains ONCE after proof' (
        $r.Out -like '*After proof:*/ponytail:ponytail-audit*ONCE*') $r.Out
    Check 'post-Ponytail work is bounded to safe cuts and final proof' (
        $r.Out -like '*safe cuts/targeted checks/final proof only*') $r.Out
    $r2 = Fire -Cwd $projDD -RawStdin (New-PromptStdin -Cwd $projDD -Prompt '::deep-debug again please' -SessionId 'dd-s1')
    Check 'repeated unchanged ::deep-debug guidance is fingerprint-suppressed in the SAME session' ($r2.Exit -eq 0 -and $r2.Out -eq '') $r2.Out
    $r3 = Fire -Cwd $projDD -RawStdin (New-PromptStdin -Cwd $projDD -Prompt '::deep-debug' -SessionId 'dd-s2')
    Check 'a NEW session re-reports the ::deep-debug guidance' ($r3.Out -like '*BEFORE ::deep-debug*# **DEEP DEBUG: COMPLETE** or # **DEEP DEBUG: BLOCKED**.*') $r3.Out
    (Get-Item (Join-Path $globalClaude 'alpha.md')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(15)
    $r4 = Fire -Cwd $projDD -RawStdin (New-PromptStdin -Cwd $projDD -Prompt '::deep-debug' -SessionId 'dd-s2')
    Check 'changed rule state still re-reports while consumed dd guidance stays suppressed' (
        $r4.Out -like '*CHANGED:*alpha.md*' -and $r4.Out -notlike '*BEFORE ::deep-debug*# **DEEP DEBUG: COMPLETE** or # **DEEP DEBUG: BLOCKED**.*') $r4.Out
    # Codex shape: same graph bounds, client-native command references only.
    $projDDx = Join-Path $Work 'projDDx'; New-Item -ItemType Directory -Path $projDDx -Force | Out-Null
    $null = Fire -Cwd $projDDx -Claude $false   # consume the codex first-run baseline
    $r = Fire -Cwd $projDDx -Claude $false -RawStdin (New-PromptStdin -Cwd $projDDx -Prompt '::deep-debug' -SessionId 'ddx-s1')
    Check 'codex ::deep-debug guidance uses client-native references, not Claude slash literals' (
        $r.Out -like '*BEFORE ::deep-debug*# **DEEP DEBUG: COMPLETE** or # **DEEP DEBUG: BLOCKED**.*' -and $r.Out -like '*EVERY bug/phase*' -and $r.Out -notlike '*NATIVE command*' -and
        $r.Out -like '*verified installed ponytail-audit*' -and $r.Out -notlike '*/ponytail:ponytail-audit*' -and
        $r.Out -notlike '*/goal*') $r.Out
    $closurePrompt = New-PromptStdin -Cwd $projDD -Prompt '::final-closure' -SessionId 'dd-s2'
    $r = Fire -Cwd $projDD -RawStdin $closurePrompt
    Check 'final closure routes independently and requires the same exact verdict format' (
        $r.Out.Contains('WORKFLOWS.md Final Project Closure FULL') -and
        $r.Out.Contains('# **FINAL CLOSURE: COMPLETE** or # **FINAL CLOSURE: BLOCKED**') -and
        $r.Out.Contains('bold H1, plain LTR (no RLM/RLI/PDI), exactly two blank lines before and after')) $r.Out
    $r = Fire -Cwd $projDD -RawStdin $closurePrompt
    Check 'unchanged final-closure guidance is silent on the same session' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # =====================================================================
    Write-Host '--- TypeScript-first guidance on file writes and transcript ---' -ForegroundColor Cyan
    $tsRepo = Join-Path $Work 'ts workspace'; [void][IO.Directory]::CreateDirectory($tsRepo)
    [IO.File]::WriteAllText((Join-Path $tsRepo 'package.json'), '{}')
    function Invoke-TsWrite {
        param([string]$Root, [string]$File, [string]$Session = 'ts-write', [string]$Tool = 'Write')
        $payload = @{ cwd=$Root; hook_event_name='PreToolUse'; session_id=$Session; tool_name=$Tool; tool_input=@{file_path=$File} } | ConvertTo-Json -Depth 4
        return (Fire -Cwd $Root -RawStdin $payload)
    }
    foreach ($file in @('dist/app.js', 'build/app.js', 'out/app.js', '.next/app.js', '.nuxt/app.js', '.output/app.js', 'node_modules/x.js', 'coverage/x.js', '.svelte-kit/x.js', 'vendor/x.js', 'src/app.min.js', 'src/app.generated.js', 'src/app.bundle.js', 'eslint.config.js', 'vite.config.mjs', '.prettierrc.cjs', 'src/app.ts', '../outside.js')) {
        $r = Invoke-TsWrite $tsRepo $file
        Check ('TypeScript guidance excludes ' + $file) ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    }
    $r = Invoke-TsWrite $tsRepo 'src/app.js'
    $tsNote = Get-AdditionalContext $r.Out
    Check 'first-party JS write gets the TypeScript policy without a deny' (
        $tsNote.Contains('TypeScript-First Development Policy') -and $tsNote.Contains('"strict": true') -and
        $tsNote.Contains('no any or @ts-ignore') -and $r.Out -notmatch '"permissionDecision"|"decision"') $r.Out
    $r = Invoke-TsWrite $tsRepo 'src/app.jsx' -Tool Edit
    Check 'the same session receives no duplicate TypeScript advisory' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Invoke-TsWrite $tsRepo 'test/app.test.cjs' -Session 'ts-new' -Tool MultiEdit
    Check 'a new session catches JS tests through MultiEdit' ($r.Out -match 'TypeScript-First Development Policy') $r.Out
    foreach ($manifest in @('Cargo.toml','pyproject.toml')) {
        $otherRepo = Join-Path $Work ($manifest + '-only'); [void][IO.Directory]::CreateDirectory($otherRepo)
        [IO.File]::WriteAllText((Join-Path $otherRepo $manifest), '')
        $r = Invoke-TsWrite $otherRepo 'src/app.js'
        Check ('TypeScript policy stays silent in ' + $manifest + '-only project') ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    }
    $r = Fire -Cwd $tsRepo -RawStdin (New-PromptStdin $tsRepo 'Create a JavaScript test file.' 'ts-prompt')
    Check 'JS creation prompt gets workspace guidance' ($r.Out -match 'TypeScript-First Development Policy') $r.Out
    $tsTranscript = Join-Path $Work 'ts-write.jsonl'
    [IO.File]::WriteAllText($tsTranscript, '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"src/app.mjs"}}]}}')
    $tsStop = @{ cwd=$tsRepo; hook_event_name='Stop'; session_id='ts-stop'; transcript_path=$tsTranscript } | ConvertTo-Json -Depth 4
    $r = Fire -Cwd $tsRepo -RawStdin $tsStop
    Check 'Stop recognizes first-party JS transcript writes without making TypeScript a gate' (
        $r.Out -match 'TypeScript-First Development Policy' -and $r.Out -notmatch '"decision"') $r.Out
    $r = Fire -Cwd $tsRepo -RawStdin $tsStop
    Check 'unchanged Stop does not repeat TypeScript guidance' ($r.Exit -eq 0 -and $r.Out -notmatch 'TypeScript-First Development Policy') $r.Out

    Write-Host '--- closing half: the "Rules applied:" confirmation at Stop/SubagentStop ---' -ForegroundColor Cyan
    # A JSONL session transcript, written the way a client writes one: each entry
    # is a JSON object on its own line, so a real newline inside a message
    # arrives as the two-character \n ESCAPE. The closing detector is anchored on
    # exactly that, so the fixtures must reproduce it rather than write flat text.
    function New-RulesTranscript {
        param([string]$Name, [string]$ToolName, [string]$FinalText)
        $path = Join-Path $Work ($Name + '.jsonl')
        $lines = New-Object System.Collections.Generic.List[string]
        if ($ToolName -ne '') {
            $lines.Add((@{ type = 'assistant'; message = @{ content = @(@{ type = 'tool_use'; name = $ToolName; input = @{ file_path = 'a.ps1' } }) } } | ConvertTo-Json -Compress -Depth 8)) | Out-Null
        }
        $lines.Add((@{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = $FinalText }) } } | ConvertTo-Json -Compress -Depth 8)) | Out-Null
        [System.IO.File]::WriteAllText($path, (($lines.ToArray() -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding $false))
        return $path
    }
    function New-StopStdin {
        param([string]$Cwd, [string]$Transcript = '', [string]$SessionId = 't', [string]$EventName = 'Stop', [bool]$StopActive = $false)
        $o = @{ session_id = $SessionId; cwd = $Cwd; hook_event_name = $EventName }
        if ($Transcript -ne '') {
            $o['transcript_path'] = $Transcript
            # The child final response belongs to its documented child path.
            if ($EventName -eq 'SubagentStop') { $o['agent_transcript_path'] = $Transcript; $o['agent_id'] = 'fixture-child' }
        }
        if ($StopActive) { $o['stop_hook_active'] = $true }
        return ($o | ConvertTo-Json)
    }
    # A hook copy with its own .env, so the enforcement switch can be exercised
    # without writing a .env next to the real shipped hook.
    function New-ConfiguredRulesHookCopy {
        param([string]$Enforcement, [string]$ExtraEnv = '')
        $dir = Join-Path $Work ('rulescopy-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Copy-Item -Path (Join-Path $ScriptRoot '../hooks/Rules-Check/*.ps1') -Destination $dir
        Copy-TestRuntimeLibraries -SourceHookLib (Join-Path $ScriptRoot '../hooks/_hooklib.ps1') -Destination (Join-Path $Work '_hooklib.ps1')
        [System.IO.File]::WriteAllText((Join-Path $dir '.env'), ("RULES_CONFIRMATION_ENFORCEMENT=" + $Enforcement + "`r`n" + $ExtraEnv))
        return (Join-Path $dir 'Rules-Check.ps1')
    }

    $closeProj = Join-Path $Work 'projClose'; New-Item -ItemType Directory -Path $closeProj -Force | Out-Null
    New-RuleFile (Join-Path $closeProj '.claude\rules') 'project-rule.md'
    $tEdit = New-RulesTranscript 'rc-edit' 'Edit' "Done.`nI changed a file."
    $tEditConfirmed = New-RulesTranscript 'rc-edit-ok' 'Edit' "Done.`nRules applied: project-rule.md (naming), alpha.md (structure)"
    $tReadOnly = New-RulesTranscript 'rc-readonly' 'Read' "Here is the answer."

    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-default')
    Check 'default missing rules line after edits is a block (spec 036)' ($r.Out -match 'Rules applied:' -and $r.Out -match '"decision"\s*:\s*"block"') $r.Out
    $Hook = New-ConfiguredRulesHookCopy 'block'
    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-b1')
    Check 'edits + no confirmation -> a real block decision' ($r.Out -match '"decision"\s*:\s*"block"') $r.Out
    Check 'the block carries no rule-file menu (spec 040)' ($r.Out -notmatch 'Governing rule files:' -and $r.Out -notmatch 'project-rule\.md') $r.Out
    Check 'the block says auto-loaded files or none suffice' ($r.Out -match 'Auto-loaded files, or none - <reason>, are enough') $r.Out
    $closingReason = [string](($r.Out | ConvertFrom-Json).reason)
    Check 'the block names the exact single action that clears it' (
        $closingReason.Contains('Final standalone "Rules applied: <actual files + purpose>"') -and
        $closingReason.Contains('disclose unread rules')) $closingReason
    Check '"none - <reason>" is offered as a legitimate answer, not a forced claim' (
        $r.Out -match 'Rules applied: none - <reason>') $r.Out
    # An unchanged failure blocks ONCE per session (global-hook-rules.md: a gate
    # must not loop on the same unchanged state).
    $r2 = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-b1')
    Check 'the SAME unchanged failure does not block twice in one session' ($r2.Exit -eq 0 -and $r2.Out -eq '') $r2.Out
    $r3 = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-b2')
    Check 'a NEW session with the same failure blocks again' ($r3.Out -match '"decision"\s*:\s*"block"') $r3.Out

    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEditConfirmed -SessionId 'close-ok')
    Check 'the confirmation line present -> silent, no block' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # SELF-SATISFACTION PROBE: this hook's own output lands in the transcript it
    # later reads. A transcript containing ONLY the hook's instruction text must
    # NOT count as the agent having written the confirmation, or the hook clears
    # its own block on the next stop.
    $ownText = 'CLOSING REQUIREMENT - end the final task summary with its own line starting "Rules applied:" naming the rule files above that actually governed this work. TO CLEAR THIS: add one line to the final summary, on its own line, starting exactly with "Rules applied:" and naming the rule files - e.g. "Rules applied: global-hook-rules.md (gate conditions)".'
    $tSelf = New-RulesTranscript 'rc-self' 'Edit' $ownText
    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tSelf -SessionId 'close-self')
    Check 'the hook''s OWN instruction text in the transcript never satisfies the gate' ($r.Out -match '"decision"\s*:\s*"block"') $r.Out

    # No observed file change -> the hook cannot show the rules were load-bearing,
    # so it advises and must never block.
    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tReadOnly -SessionId 'close-ro')
    Check 'a read-only session is advised, never blocked' (
        $r.Out -match 'no rule-compliance confirmation found' -and $r.Out -notmatch '"decision"') $r.Out

    # UNKNOWN transcript: never an all-clear, never a block.
    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript (Join-Path $Work 'no-such-transcript.jsonl') -SessionId 'close-u1')
    Check 'a missing transcript is silently unknown, never an all-clear' (
        $r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -SessionId 'close-u2')
    Check 'no transcript_path is silently unknown as well' (
        $r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -eq '') $r.Out

    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-sa' -StopActive $true)
    # stop_hook_active means "a Stop gate blocked and the agent is coming
    # back" - NOT "YOU blocked". Thirteen gates share the one flag, so a gate
    # standing down on it alone went silent for somebody else's block, and
    # the next Stop ran with the secret-leak, UTF-8 and CI gates all muted.
    # Each gate now stands down only on its OWN re-entry, proven by a marker
    # it writes itself immediately before it blocks.
    Check 'stop_hook_active ALONE does not silence the gate (another hook blocked, not this one)' ($r.Exit -eq 0 -and $r.Out -ne '') $r.Out

    $r = Fire -Cwd $closeProj -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-sub' -EventName 'SubagentStop')
    Check 'SubagentStop gets the same gate as Stop' ($r.Out -match '"decision"\s*:\s*"block"') $r.Out

    # Relevance gate: with no rules anywhere there is nothing to confirm.
    $noRulesProj = Join-Path $Work 'projCloseNoRules'; New-Item -ItemType Directory -Path $noRulesProj -Force | Out-Null
    $emptyHome = Join-Path $Work 'empty-home'; New-Item -ItemType Directory -Path $emptyHome -Force | Out-Null
    $savedFakeHome = $FakeHome
    $FakeHome = $emptyHome
    $r = Fire -Cwd $noRulesProj -RawStdin (New-StopStdin -Cwd $noRulesProj -Transcript $tEdit -SessionId 'close-nr')
    Check 'no rule files anywhere -> silent at Stop (nothing governed this task)' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $FakeHome = $savedFakeHome

    # The enforcement switch.
    $advHook = New-ConfiguredRulesHookCopy 'advisory'
    $r = Fire -Cwd $closeProj -HookPath $advHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-adv')
    Check 'advisory mode reports the same finding without a block decision' (
        $r.Out -match 'files edited; final governing rules missing' -and $r.Out -notmatch '"decision"') $r.Out
    $offHook = New-ConfiguredRulesHookCopy 'off'
    $r = Fire -Cwd $closeProj -HookPath $offHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-off')
    Check 'off mode skips the closing check entirely' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $badHook = New-ConfiguredRulesHookCopy 'nonsense-value'
    $r = Fire -Cwd $closeProj -HookPath $badHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-bad')
    Check 'an invalid enforcement value falls back to block' ($r.Out -match '"decision"\s*:\s*"block"') $r.Out

    # READ EVIDENCE (spec 036 FR-036-05): an on-demand rule named in the line
    # must have been Read in the session; auto-loaded files need no read.
    $sourceDir = Join-Path $Work 'rule-source'
    New-RuleFile $sourceDir 'global-test-rules.md'
    New-RuleFile $sourceDir 'project-rule.md'
    $readHook = New-ConfiguredRulesHookCopy 'block' ('RULES_SOURCE_DIR=' + $sourceDir + "`r`n")
    function New-ReadTranscript {
        param([string]$Name, [string[]]$Reads, [string]$FinalText)
        $path = Join-Path $Work ($Name + '.jsonl')
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add((@{ type = 'assistant'; message = @{ content = @(@{ type = 'tool_use'; name = 'Edit'; input = @{ file_path = 'a.ps1' } }) } } | ConvertTo-Json -Compress -Depth 8)) | Out-Null
        foreach ($read in $Reads) { $lines.Add((@{ type = 'assistant'; message = @{ content = @(@{ type = 'tool_use'; name = 'Read'; input = @{ file_path = $read } }) } } | ConvertTo-Json -Compress -Depth 8)) | Out-Null }
        $lines.Add((@{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = $FinalText }) } } | ConvertTo-Json -Compress -Depth 8)) | Out-Null
        [System.IO.File]::WriteAllText($path, (($lines.ToArray() -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding $false))
        return $path
    }
    $tUnread = New-ReadTranscript 'rc-unread' @() "Done.`nRules applied: global-test-rules.md (tests), project-rule.md (naming)"
    $r = Fire -Cwd $closeProj -HookPath $readHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tUnread -SessionId 'read-1')
    Check 'a claimed on-demand rule never Read -> block naming it' ($r.Out -match '"decision"\s*:\s*"block"' -and $r.Out -match 'global-test-rules\.md' -and $r.Out -notmatch 'project-rule\.md') $r.Out
    $tRead = New-ReadTranscript 'rc-read' @((Join-Path $sourceDir 'global-test-rules.md')) "Done.`nRules applied: global-test-rules.md (tests), project-rule.md (naming)"
    $r = Fire -Cwd $closeProj -HookPath $readHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tRead -SessionId 'read-2')
    Check 'the same claim with a recorded Read passes silently' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $tLoaded = New-ReadTranscript 'rc-loaded' @() "Done.`nRules applied: project-rule.md (naming)"
    $r = Fire -Cwd $closeProj -HookPath $readHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tLoaded -SessionId 'read-3')
    Check 'a claim naming only auto-loaded rule files needs no read' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $tNone = New-ReadTranscript 'rc-none' @() "Done.`nRules applied: none - only a typo was fixed"
    $r = Fire -Cwd $closeProj -HookPath $readHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tNone -SessionId 'read-4')
    Check '"none - <reason>" demands no read evidence' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $closeProj -HookPath $readHook -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tUnread -SessionId 'read-1')
    Check 'the unread-rules refusal is not repeated for the same state' ($r.Out -notmatch '"decision"') $r.Out

    # The requirement is stated BEFORE the work, so the gate is never the first
    # the agent hears of it.
    $preProj = Join-Path $Work 'projClosePre'; New-Item -ItemType Directory -Path $preProj -Force | Out-Null
    New-RuleFile (Join-Path $preProj '.claude\rules') 'pre-rule.md'
    $r = Fire -Cwd $preProj
    Check 'the pre-task note states the closing "Rules applied:" requirement up front' (
        $r.Out -match 'Final standalone' -and $r.Out -match 'Rules applied:') $r.Out

    # 5.1 host parity for the gate.
    $r = Fire -Cwd $closeProj -Exe 'powershell.exe' -RawStdin (New-StopStdin -Cwd $closeProj -Transcript $tEdit -SessionId 'close-51')
    Check '5.1 host: the Stop gate produces the same block decision' (
        $r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match '"decision"\s*:\s*"block"') $r.Out

    $Hook = Join-Path (Split-Path -Parent $PSScriptRoot) 'hooks/Rules-Check/Rules-Check.ps1'
    # Language advisory uses the existing entry point, even when rules did not move.
    $languageProj = Join-Path $Work 'language-choice'
    [void][IO.Directory]::CreateDirectory($languageProj)
    $null = Fire -Cwd $languageProj
    foreach ($case in @(
        @('new-project','Start a new project for a CLI'),
        @('language','Which programming language should this use?'),
        @('platform','Design a cross-platform desktop app with Tauri'),
        @('migration','Migrate this Python service to Rust')
    )) {
        $session = 'language-' + $case[0]
        $r = Fire -Cwd $languageProj -RawStdin (New-PromptStdin $languageProj $case[1] $session)
        $ctx = Get-AdditionalContext $r.Out
        Check ('language advisory: ' + $case[0]) ($r.Exit -eq 0 -and $r.Err -eq '' -and $ctx -match 'LANGUAGE:' -and $ctx -match 'global-architecture-rules.md FULL' -and $ctx -match 'migration/runtime/framework: separate consent' -and $r.Out -notmatch '"decision"') $r.Out
        $r = Fire -Cwd $languageProj -RawStdin (New-PromptStdin $languageProj $case[1] $session)
        Check ('unchanged language category quiet: ' + $case[0]) ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    }
    $r = Fire -Cwd $languageProj -RawStdin (New-PromptStdin $languageProj 'Start a new project for a CLI' 'language-new-project')
    Check 'category alternation never repeats unchanged guidance' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $languageProj -RawStdin (New-PromptStdin $languageProj 'Fix port handling in the Rust CLI' 'language-port')
    Check 'network port fix is not a language migration' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $languageProj -RawStdin (New-PromptStdin $languageProj 'Fix a Rust parser bug in the existing project' 'language-narrow')
    Check 'narrow existing-language fix gets no migration reminder' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $languageProj -RawStdin (New-PromptStdin $languageProj 'Start a new project; keep Python as explicitly required' 'language-override')
    $ctx = Get-AdditionalContext $r.Out
    Check 'language advisory preserves explicit override and no installation authority' ($ctx -match 'global-architecture-rules.md FULL' -and $ctx -match 'Narrow fix keeps stack' -and $ctx -match 'separate consent' -and $ctx -match 'No execution') $r.Out
    $faPrompt = -join ([char[]]@(0x067E,0x0631,0x0648,0x0698,0x0647,0x0020,0x062C,0x062F,0x06CC,0x062F))
    $r = Fire -Cwd $languageProj -Exe 'powershell.exe' -RawStdin (New-PromptStdin $languageProj $faPrompt 'language-fa')
    Check 'UTF-8 Persian language decision works on 5.1' ($r.Exit -eq 0 -and $r.Err -eq '' -and $r.Out -match 'LANGUAGE:') $r.Out
    $null = Fire -Cwd $languageProj -Claude $false
    $r = Fire -Cwd $languageProj -Claude $false -RawStdin (New-PromptStdin $languageProj 'Choose a language for Web UI' 'language-codex')
    Check 'Codex language reminder keeps context-only shape' ($r.Exit -eq 0 -and $r.Out -match 'LANGUAGE:' -and $r.Out -notmatch '"decision"') $r.Out

    Write-Host '--- V103: Telegram bot advisory ---' -ForegroundColor Cyan
    $tgPrompt = [IO.Path]::Combine($Work, 'tg-prompt'); [void][IO.Directory]::CreateDirectory($tgPrompt)
    $tgManifest = [IO.Path]::Combine($Work, 'tg-manifest'); [void][IO.Directory]::CreateDirectory($tgManifest)
    [IO.File]::WriteAllText((Join-Path $tgManifest 'Cargo.toml'), "[dependencies]`nteloxide = ""0.13""`n")
    $tgPlain = [IO.Path]::Combine($Work, 'tg-plain'); [void][IO.Directory]::CreateDirectory($tgPlain)
    [IO.File]::WriteAllText((Join-Path $tgPlain 'Cargo.toml'), "[dependencies]`nserde = ""1""`n")
    foreach ($d in @($tgPrompt, $tgManifest, $tgPlain)) { $null = Fire -Cwd $d }
    $r = Fire -Cwd $tgPrompt -RawStdin (New-PromptStdin $tgPrompt 'Add /language to the Telegram bot sub-user bot' 'tg-prompt-1')
    $ctx = Get-AdditionalContext $r.Out
    Check 'V103 Telegram prompt emits the bot advisory' ($r.Exit -eq 0 -and $ctx -match 'TELEGRAM BOT:' -and $ctx -match 'setMyCommands' -and $ctx -match 'English-only' -and $r.Out -notmatch '"decision"') $r.Out
    $r = Fire -Cwd $tgPrompt -RawStdin (New-PromptStdin $tgPrompt 'Add /language to the Telegram bot sub-user bot' 'tg-prompt-1')
    Check 'V103 Telegram advisory is quiet on a repeat in the same session' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out
    $r = Fire -Cwd $tgManifest -RawStdin (New-PromptStdin $tgManifest 'Fix the parser' 'tg-manifest-1')
    Check 'V103 Telegram manifest dependency emits the advisory' ($r.Exit -eq 0 -and (Get-AdditionalContext $r.Out) -match 'TELEGRAM BOT:') $r.Out
    $r = Fire -Cwd $tgPlain -RawStdin (New-PromptStdin $tgPlain 'Fix the parser' 'tg-plain-1')
    Check 'V103 non-Telegram project stays silent' ($r.Exit -eq 0 -and $r.Out -eq '') $r.Out

    # =====================================================================
    Write-Host '--- E-01: static safety + installed-runtime parity ---' -ForegroundColor Cyan
    # The hook only REFERENCES native commands as text; it must never gain an
    # execution path (same static assertion style as the Test-Run-Guard suite).
    $hookText = [System.IO.File]::ReadAllText($Hook)
    Check 'hook source has NO execution primitives (Start-Process/Invoke-Expression/iex/call operator on data)' (
        $hookText -notmatch 'Start-Process' -and $hookText -notmatch 'Invoke-Expression' -and
        $hookText -notmatch '(?i)\biex\b' -and $hookText -notmatch '&\s*\$') $hookText.Substring(0, 200)
    Check 'the ledger goal and /ponytail:ponytail-audit appear in source as referenced text, no NATIVE-command goal claim' (
        $hookText -like '*BEFORE ::deep-debug read WORKFLOWS.md Deep Debug/skill-policy-deep-debug.md/CODEWORDS.md FULL, EVERY bug/phase*' -and $hookText -like '*/ponytail:ponytail-audit*' -and $hookText -notlike '*NATIVE command*')
    # Installed-runtime parity: the runtime copy installed above must produce
    # byte-identical ::deep-debug guidance to the source hook (same client,
    # same prompt, fresh per-project state for each).
    $runtimeCopy = Join-Path $tgtC '.claude\hooks\Hook-Maker\Rules-Check\Rules-Check.ps1'
    $parityA = Join-Path $Work 'parityA'; New-Item -ItemType Directory -Path $parityA -Force | Out-Null
    $parityB = Join-Path $Work 'parityB'; New-Item -ItemType Directory -Path $parityB -Force | Out-Null
    $null = Fire -Cwd $parityA
    $null = Fire -Cwd $parityB -HookPath $runtimeCopy
    $rSrc = Fire -Cwd $parityA -RawStdin (New-PromptStdin -Cwd $parityA -Prompt '::deep-debug' -SessionId 'par-1')
    $rCopy = Fire -Cwd $parityB -HookPath $runtimeCopy -RawStdin (New-PromptStdin -Cwd $parityB -Prompt '::deep-debug' -SessionId 'par-1')
    $srcCtx = Get-AdditionalContext $rSrc.Out
    $copyCtx = Get-AdditionalContext $rCopy.Out
    Check 'installed runtime copy emits IDENTICAL ::deep-debug guidance to the source hook' (
        $srcCtx -ne '' -and $srcCtx -eq $copyCtx) ('src=[' + $srcCtx + '] copy=[' + $copyCtx + ']')
}
finally {
    $env:USERPROFILE = $SavedUserProfile
    $env:LOCALAPPDATA = $SavedLocalAppData
    if ($null -ne $SavedClaudeDir) { $env:CLAUDE_PROJECT_DIR = $SavedClaudeDir } else { Remove-Item Env:CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue }
    $env:HOOKMAKER_STATE_DIR = $SavedHookMakerStateDir
    if (-not $KeepArtifacts) {
        if (-not (Remove-TestWorkspace $Work)) { $script:Fail++ }
    }
}

Write-Host ''
Write-Host ("Passed: $script:Pass  Failed: $script:Fail") -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
exit $script:Fail
