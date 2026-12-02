# RulesCheck - the configured rules at BOTH ends of the task.
#
# BEFORE work starts (SessionStart, UserPromptSubmit) it lists the rules that
# govern this project: the user's GLOBAL rules (~\.claude\rules or
# ~\.codex\rules) and the current project's LOCAL rules
# (<project>\.claude\rules or <project>\.codex\rules).
#
# AFTER the work (Stop, SubagentStop) it checks that the closing summary
# actually CONFIRMS which of those rules were read and applied. Listing rules at
# the start is a request; this half is the verification, and it is the reason
# the hook exists at all - the pre-task note alone was routinely acknowledged
# and then ignored.
#
# ROLE (global-hook-rules.md, "Hook Roles"): DETECTOR/ADVISORY before, GATE
# after - and the gate is narrow on purpose. It blocks on one confirmed,
# reproducible condition: rule files exist for this project, the session
# transcript shows this session actually EDITED files, and the closing summary
# carries no line starting "Rules applied:". All three are facts the hook read.
# A read-only or advice-only session gets a non-blocking advisory instead,
# because the hook cannot prove the rules were load-bearing there.
#
# The required line names WHICH rule files governed the work (the block message
# lists the exact candidates), so it is evidence, not the bare "done"
# acknowledgement the rules forbid. "Rules applied: none - <reason>" is a valid
# answer when nothing applied.
#
# WHY THE MATCH IS ANCHORED: this hook's own output lands in the transcript it
# later reads, so an unanchored search would be satisfied by the hook's own
# instruction text. The pattern requires the token at the START of a transcript
# line (a literal \n escape inside a JSONL string, or a real line break), and no
# line this hook emits ever starts with it.
#
# Client awareness: Claude Code exports CLAUDE_PROJECT_DIR on every spawned
# hook process (official docs), Codex does not - so the hook auto-detects
# which client is running and checks that client's rules directories. An
# explicit -Client claude|codex parameter overrides the detection.
#
# Token-efficient by design:
# - First check of a project: lists ALL rules files once and asks the AI to
#   confirm they are read before starting.
# - Afterwards it stays completely silent until a rules file is ADDED,
#   CHANGED, or REMOVED (fingerprint per project + client); then it reports
#   exactly what moved and asks for a re-read of those files only.
#
# Canonical rule routing (E-01), appended to the same fingerprint-gated note:
# - the canonical rule set is named by its canonical INSTALLED filenames only
#   (custom-instructions.md, WORKFLOWS.md, CODEWORDS.md,
#   ai-context-memory-policy.md, global-hook-rules.md, global-test-rules.md,
#   global-github-automation-rules.md; global-mcp-rules.md only for MCP work;
#   graphify.md only for codebase navigation) - never an uploaded/
#   version-suffixed copy such as "custom-instructions (17).md" (those are
#   additionally flagged when they appear in a rules directory);
# - EXACTLY ONE skill policy by detected client (codex ->
#   skill-policy-codex-optimized.md, claude/non-codex -> skill-policy.md),
#   never both;
# - strict-UTF-8 guidance for all newly written/modified text (BOM and no-BOM
#   are both UTF-8; any non-UTF-8 exception needs narrow scope + exact
#   encoding + technical reason + forcing system + verification).
# A standalone `::deep-debug` codeword on UserPromptSubmit additionally gets
# the bounded composite-workflow guardrails (the fixed goal held in the task ledger,
# ::multi-agent = one integration + final verification, Ponytail exactly once,
# no post-Ponytail loops), once per session per project+client. Ordinary prose
# "deep debug" never triggers that path (CODEWORDS.md: standalone :: token).
# DETECTOR/ADVISORY only: the hook reminds and routes; it never executes a
# slash command, codeword, or skill.
#
# FAIL-OPEN / UNKNOWN: an absent or unreadable transcript is UNKNOWN, never an
# all-clear and never a block - the requirement is then stated as a plain
# advisory that says so. Same for a client whose transcript this hook cannot
# parse: no edit evidence means advisory, never a gate.
#
# Optional .env next to this script (copy .env.example):
#   GLOBAL_RULES_DIR  overrides the global rules directory (default:
#                     <home>\.claude\rules or <home>\.codex\rules by client)
#   RULES_CONFIRMATION_ENFORCEMENT  block (default, spec 036) | advisory | off
#   RULES_SOURCE_DIR  on-demand rule folder; default: the router's RULES = line

param(
    # 'claude', 'codex', or '' for auto-detection via CLAUDE_PROJECT_DIR.
    [string]$Client = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\_hooklib.ps1')
. (Join-Path $PSScriptRoot '..\_scope.ps1')

$hookInput = Read-HookInput
if ($null -eq $hookInput) {
    exit 0
}
# Receipt for this Stop round (spec 007 RD-4): running now; pass, block or error
# when the gate finishes. A timeout kill leaves it running, never a pass.
$gateReceipt = if (Get-Command Start-StopGateReceipt -ErrorAction SilentlyContinue) { Start-StopGateReceipt -HookInput $hookInput -HookName 'Rules-Check' } else { $null }
$tsAdvice = ''
try {
$cwd = [string](Get-Field $hookInput 'cwd')
if ([string]::IsNullOrWhiteSpace($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) {
    exit 0
}
$eventName = [string](Get-Field $hookInput 'hook_event_name')
if ([string]::IsNullOrWhiteSpace($eventName)) {
    $eventName = 'SessionStart'
}
if ($eventName -notin @('SessionStart', 'UserPromptSubmit', 'Stop', 'SubagentStop', 'PreToolUse')) {
    exit 0
}
$closing = ($eventName -eq 'Stop' -or $eventName -eq 'SubagentStop')
# A Stop hook that re-fires on its own block is the classic hook loop; the
# client sets this flag on the re-entry and every Stop handler must honour it.
if ($closing) {
    # Stand down only on THIS hook's own re-entry: `stop_hook_active` is set
    # for ANY gate's block, and exiting on it alone let one block silence the
    # other twelve on the same Stop.
    if (Test-StopStandDown -HookInput $hookInput -HookName 'Rules-Check') { exit 0 }
}

# ---- which client is running? ----
# Resolved by the ONE shared function in _hooklib.ps1 rather than inline here.
# The old inline form treated ABSENCE of CLAUDE_PROJECT_DIR as proof of Codex,
# which silently handed any third client Codex's rules directory.
$Client = Get-HookClientId -Explicit $Client
if ($Client -eq 'unknown') {
    # An explicit -Client value that is not a known client. This hook cannot
    # guess whose rules to check, and guessing is exactly the defect being
    # fixed, so it stays silent rather than checking the wrong client's rules.
    exit 0
}
$clientDirName = '.' + $Client

# ---- optional .env ----
$config = Read-HookEnv (Join-Path $PSScriptRoot '.env')
$stateDir = Join-Path $env:LOCALAPPDATA 'HookMaker\state'
. (Join-Path $PSScriptRoot '_typescriptfirst.ps1')
$tsAdvice = Get-TypeScriptFirstAdvice -HookInput $hookInput -Root $cwd -EventName $eventName -StateDirectory $stateDir -Client $Client
if ($eventName -eq 'PreToolUse') {
    if ($tsAdvice -ne '') { $null = Write-HookResult -EventName $eventName -Kind 'advisory' -Message $tsAdvice }
    $tsAdvice = ''
    exit 0
}

# ---- rules directories: global (home) + local (project) ----
# USERPROFILE first: Windows PowerShell 5.1 derives $HOME from HOMEDRIVE/HOMEPATH,
# which can disagree with the profile the user actually means.
$homeDir = [string]$env:USERPROFILE
if ([string]::IsNullOrWhiteSpace($homeDir)) {
    $homeDir = [string]$HOME
}
$globalRulesDir = ''
if ($config.ContainsKey('GLOBAL_RULES_DIR') -and $config['GLOBAL_RULES_DIR'] -ne '') {
    $globalRulesDir = $config['GLOBAL_RULES_DIR']
}
elseif (-not [string]::IsNullOrWhiteSpace($homeDir)) {
    $globalRulesDir = Join-Path $homeDir (Join-Path $clientDirName 'rules')
}
$projectRulesDir = Join-Path $cwd (Join-Path $clientDirName 'rules')

$ruleSets = @(
    [pscustomobject]@{ Label = 'Global rules'; Dir = $globalRulesDir },
    [pscustomobject]@{ Label = 'Project rules'; Dir = $projectRulesDir }
)

# One line per rules file: <path>|<size>|<mtimeUtcTicks>. The joined lines ARE
# the fingerprint; a diff against the stored lines names what moved.
$currentEntries = @{}
foreach ($set in $ruleSets) {
    if ($set.Dir -eq '' -or -not (Test-Path -LiteralPath $set.Dir -PathType Container)) { continue }
    foreach ($file in @(Get-ChildItem -LiteralPath $set.Dir -Recurse -Filter '*.md' -File -ErrorAction SilentlyContinue)) {
        $currentEntries[$file.FullName] = $file.FullName + '|' + $file.Length + '|' + $file.LastWriteTimeUtc.Ticks
    }
}

# The exact wording the closing summary must carry. One definition, shared by
# the pre-task instruction, the closing block message and the detector, so they
# cannot drift apart.
$script:RulesRequiredLine = 'Rules applied: <files + purpose> OR "Rules applied: none - <reason>"'
$script:RulesRequirement = 'Final standalone "Rules applied: <files + purpose>" or "Rules applied: none - <reason>".'

# ============================ CLOSING HALF ==================================
# Stop / SubagentStop: was the rule set actually read and applied, and does the
# summary say so? Everything below is read-only; nothing here writes into the
# scanned project.
if ($closing) {
    $sessionId = [string](Get-Field $hookInput 'session_id')
    $projectKey = Get-ShortHash $cwd.ToLowerInvariant()
    $gatePath = Join-Path $stateDir ('RulesCheck-close-' + $Client + '-' + $projectKey + '.txt')

    # Block by default since spec 036 (user decision 2026-11-16); advisory and
    # off stay explicit choices, an invalid value falls back to the default.
    $enforcement = 'block'
    if ($config.ContainsKey('RULES_CONFIRMATION_ENFORCEMENT')) {
        $raw = ([string]$config['RULES_CONFIRMATION_ENFORCEMENT']).Trim().ToLowerInvariant()
        if ($raw -eq 'block' -or $raw -eq 'advisory' -or $raw -eq 'off') { $enforcement = $raw }
    }
    if ($enforcement -eq 'off') { exit 0 }

    # Relevance gate: no rule files anywhere means nothing governed this task,
    # so there is nothing to confirm and nothing to say.
    if ($currentEntries.Count -eq 0) { exit 0 }

    # ---- bounded transcript probe -----------------------------------------
    # A private copy rather than a shared helper: hooks\_hooklib.ps1 is owned
    # elsewhere in this change. Shared read (a live writer is never blocked),
    # bounded tail; the text is only searched - never stored, printed or hashed.
    # $null means UNKNOWN, which must never become an all-clear.
    function Get-TranscriptTailText {
        param([string]$Path, [int]$TailBytes = 262144)
        if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        try {
            $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $take = [int][Math]::Min([int64]$TailBytes, $stream.Length)
                if ($take -le 0) { return $null }
                if ($stream.Length -gt $take) { [void]$stream.Seek(-$take, [System.IO.SeekOrigin]::End) }
                $buffer = New-Object byte[] $take
                # Read in a LOOP: a single Read may legally return fewer bytes
                # than asked for, and a short read would look like a missing
                # confirmation line - i.e. it would produce a FALSE BLOCK.
                $filled = 0
                while ($filled -lt $take) {
                    $chunk = $stream.Read($buffer, $filled, $take - $filled)
                    if ($chunk -le 0) { break }
                    $filled += $chunk
                }
                if ($filled -le 0) { return $null }
                return [System.Text.Encoding]::UTF8.GetString($buffer, 0, $filled)
            }
            finally { $stream.Dispose() }
        }
        catch { return $null }
    }

# Which transcript the FALLBACK reader should open when _stoplib.ps1 is absent.
# A subagent event must never be answered from the parent's transcript.
function Get-EvidenceTranscriptFallbackPath {
    param($HookInput)
    return (Get-EvidenceTranscriptPath -HookInput $HookInput)
}


    # READ EVIDENCE (spec 036 FR-036-05). A claimed *.md that exists only in
    # the on-demand rule source (the router's RULES = line, or RULES_SOURCE_DIR)
    # and is neither auto-loaded nor Read in this transcript is a claim without
    # a read. Claude transcripts only: another client's record carries no Read
    # calls this parser knows, and no evidence is never a refusal. Unknown
    # (no source, partial/unreadable transcript) returns nothing.
    function Get-UnreadClaimedRules {
        param([string]$Value)
        if ($Client -ne 'claude' -or $Value -match '^(?i)none\b') { return @() }
        $claimed = @([regex]::Matches($Value, '[A-Za-z0-9_.\-]+\.md\b') | ForEach-Object { $_.Value } | Sort-Object -Unique)
        if ($claimed.Count -eq 0) { return @() }
        $sourceDir = ''
        if ($config.ContainsKey('RULES_SOURCE_DIR')) { $sourceDir = ([string]$config['RULES_SOURCE_DIR']).Trim() }
        if ($sourceDir -eq '' -and -not [string]::IsNullOrWhiteSpace($homeDir)) {
            try {
                $router = Join-Path $homeDir '.claude\CLAUDE.md'
                if ([IO.File]::Exists($router)) {
                    $hit = [regex]::Match([IO.File]::ReadAllText($router, [Text.Encoding]::UTF8), '(?m)RULES[ \t]*=[ \t]*([A-Za-z]:\\[^`\r\n]+)')
                    if ($hit.Success) { $sourceDir = $hit.Groups[1].Value.Trim() }
                }
            }
            catch { $sourceDir = '' }
        }
        if ($sourceDir -eq '' -or -not [IO.Directory]::Exists($sourceDir)) { return @() }
        $loaded = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($key in $currentEntries.Keys) { [void]$loaded.Add([IO.Path]::GetFileName($key)) }
        $source = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        try { foreach ($file in @(Get-ChildItem -LiteralPath $sourceDir -Recurse -Filter '*.md' -File -ErrorAction Stop)) { [void]$source.Add($file.Name) } } catch { return @() }
        $wanted = @($claimed | Where-Object { $source.Contains($_) -and -not $loaded.Contains($_) })
        if ($wanted.Count -eq 0 -or -not (Get-Command Get-TranscriptToolEvidence -ErrorAction SilentlyContinue)) { return @() }
        $record = Get-TranscriptToolEvidence -Path (Get-EvidenceTranscriptFallbackPath $hookInput)
        if (-not $record.Ok -or $record.Partial) { return @() }
        $read = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in @($record.Events)) { if ($item.Kind -eq 'read') { [void]$read.Add([IO.Path]::GetFileName([string]$item.Value)) } }
        return @($wanted | Where-Object { -not $read.Contains($_) })
    }

    # Once per session per STATE token: an unchanged answer stays silent on the
    # next Stop of the same session; a changed one reports immediately.
    function Test-ShouldReportClosing {
        param([string]$StateToken)
        $fingerprint = (Get-HookSuppressionIdentity -HookInput $hookInput) + '|' + $eventName + '|' + $StateToken
        $claim = Invoke-DeliveryClaim -Path ($gatePath + '.claims.json') -Identity (Get-DeliveryIdentity $hookInput) -Fingerprint $fingerprint
        if (-not $claim.Ok) {
            $null=$claim.Reason # R035 unknown reservation: silent.
        }
        return $claim.Admitted
    }

    # No rule-file menu here (spec 040): a list of every governing file read as
    # "you should have read all of these" and pushed agents to claim or read
    # rules the task never needed. The line names only files actually read.
    $minimalNote = 'Auto-loaded files, or none - <reason>, are enough; do not pad.'

    # EVIDENCE SOURCE (F03). The raw session tail is not this task's answer: a user
    # example, a previous task's line, or this hook's own injected text all live in
    # it, and the old regex also required a preceding newline so a valid line at the
    # very start of the response was missed. Get-ClosingAssistantText returns the
    # CURRENT final assistant response - from the event when the client supplies it,
    # otherwise the last assistant entry parsed out of the transcript (the CHILD
    # transcript for a subagent event). Unknown stays unknown.
    $evidence = $null
    if ($null -ne (Get-Command Get-ClosingAssistantText -ErrorAction SilentlyContinue)) {
        $evidence = if (Get-Command Get-TaskClosingEvidence -ErrorAction SilentlyContinue) { Get-TaskClosingEvidence -HookInput $hookInput } else { Get-ClosingAssistantText -HookInput $hookInput }    # a published wrap-up counts for its task
    }
    if ($null -ne $evidence -and $evidence.Known) { $tail = [string]$evidence.Text }
    else { $tail = $null } # UNKNOWN is not permission to search raw transcript text.
    if ($null -eq $tail) { exit 0 } # R035: unavailable state is silent, never approved.

    # Anchored at the start of a transcript line, so this hook's own instruction
    # text can never satisfy it. A short markdown prefix is tolerated.
    $confirmPattern = '(?im)(?:^|\\n)[ \t]{0,8}(?:[-*>#]+[ \t]{0,4})?(?:\*\*)?Rules[ \t]+(?:applied|followed|read)[ \t]*:'
    # SUBSTANTIVE, not merely present (L05): an empty 'Rules applied:' line
    # used to clear this gate, as did one inside a fenced example.
    if ($script:EvidenceLibReady) {
        $rulesDeclaration = Test-ClosingDeclaration -Text $tail -LabelPattern 'Rules[ 	]+(?:applied|followed|read)'
        if ($rulesDeclaration.Substantive) {
            $unread = @(Get-UnreadClaimedRules -Value ([string]$rulesDeclaration.Value))
            if ($unread.Count -eq 0 -or -not (Test-ShouldReportClosing ('unread|' + ($unread -join ',')))) { exit 0 }
            $reason = @(
                ('RULES CHECK (' + $Client + '): "Rules applied" lists unread rules: ' + ($unread -join ', ') + '.'),
                'Read each FULL or omit and note unread.'
            ) -join "`n"
            if ($tsAdvice -ne '') { $reason += "`n" + $tsAdvice; $tsAdvice = '' }
            if ($enforcement -eq 'advisory') { $emit = Write-HookResult -EventName $eventName -Kind 'advisory' -Message $reason; exit $emit.ExitCode }
            $emit = Write-StopBlockResult -HookInput $hookInput -HookName 'Rules-Check' -EventName $eventName -Reason $reason -Condition 'required-workflow'
            exit $emit.ExitCode
        }
    }
    elseif ($tail -match $confirmPattern) { exit 0 }

    # Did this session actually change files? That is what makes the rules
    # load-bearing and is the ONLY condition this hook gates on. The pattern is
    # the client's own tool-call record; a client whose transcript does not
    # carry it simply yields no evidence, and the branch below degrades to an
    # advisory rather than guessing.
    # RAW transcript, not $tail. A tool CALL is a JSONL record, and the closing
    # assistant response $tail now holds carries none - reading $tail here is what
    # silently disarmed this gate: it observed nothing and so never blocked.
    $rawTail = [string](Get-TranscriptTailText (Get-EvidenceTranscriptFallbackPath $hookInput))
    $editEvidence = ($rawTail -match '"name"[ \t]*:[ \t]*"(Edit|Write|MultiEdit|NotebookEdit|str_replace[A-Za-z_]*)"')

    if ($editEvidence) {
        if (-not (Test-ShouldReportClosing 'missing-after-edit')) { exit 0 }
        $reason = @(
            ('RULES CHECK (' + $Client + '): files edited; final governing rules missing.'),
            $minimalNote,
            # The example is deliberately kept INLINE and quoted rather than on a
            # line of its own: this message lands in the same transcript the next
            # Stop reads, and an example at the start of a line would satisfy the
            # detector - the hook would then clear its own block.
            'Final standalone "Rules applied: <actual files + purpose>"; disclose unread rules, or "Rules applied: none - <reason>".'
        ) -join "`n"
        if ($tsAdvice -ne '') { $reason += "`n" + $tsAdvice; $tsAdvice = '' }
        if ($enforcement -eq 'advisory') {
            $emit = Write-HookResult -EventName $eventName -Kind 'advisory' -Message $reason
            exit $emit.ExitCode
        }
        # Record the block so THIS hook's own re-entry is recognised; another
        # gate's block must not mute it, and its own must not repeat.
        $emit = Write-StopBlockResult -HookInput $hookInput -HookName 'Rules-Check' -EventName $eventName -Reason $reason -Condition 'required-workflow'
        exit $emit.ExitCode
    }

    # No file changes observed: the hook cannot show the rules were load-bearing
    # here, so it advises and never blocks.
    if (-not (Test-ShouldReportClosing 'missing-no-edit')) { exit 0 }
    $note = @(
        ('RULES CHECK (' + $Client + ') - no rule-compliance confirmation found in this session.'),
        $minimalNote,
        $script:RulesRequirement
    ) -join "`n"
    if ($tsAdvice -ne '') { $note += "`n" + $tsAdvice; $tsAdvice = '' }
    $emit = Write-HookResult -EventName $eventName -Kind 'advisory' -Message $note
    exit $emit.ExitCode
}
# ========================== end CLOSING HALF ================================

$statePath = Join-Path $stateDir ('RulesCheck-' + $Client + '-' + (Get-ShortHash $cwd.ToLowerInvariant()) + '.txt')
$firstRun = -not (Test-Path -LiteralPath $statePath -PathType Leaf)
$previousEntries = @{}
if (-not $firstRun) {
    try {
        foreach ($line in [System.IO.File]::ReadAllLines($statePath)) {
            if ($line.Trim() -eq '') { continue }
            $path = $line.Split('|')[0]
            $previousEntries[$path] = $line
        }
    }
    catch { $firstRun = $true }
}

. (Join-Path $PSScriptRoot '_languagechoice.ps1')
$languageNote = Get-LanguageChoiceReminder -HookInput $hookInput -Client $Client -ProjectRoot $cwd -StateDir $stateDir -PolicyEntries $currentEntries

$telegramNote = ''
. (Join-Path $PSScriptRoot '_telegrambot.ps1')
$telegramNote = Get-TelegramBotReminder -HookInput $hookInput -Client $Client -ProjectRoot $cwd -StateDir $stateDir

$researchNote = ''
if ($eventName -eq 'UserPromptSubmit' -and (Test-ExplicitResearchPrompt ([string](Get-Field $hookInput 'prompt')))) {
    $note = Get-ResearchWorkflowReminder
    $claim = Invoke-DeliveryClaim -Path (Join-Path $stateDir ('RulesCheck-research-' + $Client + '-' + (Get-ShortHash $cwd.ToLowerInvariant()) + '.claims.json')) -Identity (Get-DeliveryIdentity $hookInput) -Fingerprint (Get-ShortHash (([string](Get-Field $hookInput 'prompt')).Trim() + '|' + $note))
    if ($claim.Admitted) { $researchNote = $note }
    elseif (-not $claim.Ok) { $researchNote = '' }
}

# Nothing configured and nothing remembered -> silent, zero tokens.
if ($firstRun -and $currentEntries.Count -eq 0 -and $languageNote -eq '' -and $researchNote -eq '' -and $telegramNote -eq '' -and $tsAdvice -eq '') {
    exit 0
}

# ---- diff ----
$newFiles = New-Object System.Collections.Generic.List[string]
$changedFiles = New-Object System.Collections.Generic.List[string]
$removedFiles = New-Object System.Collections.Generic.List[string]
foreach ($path in @($currentEntries.Keys | Sort-Object)) {
    if (-not $previousEntries.ContainsKey($path)) {
        [void]$newFiles.Add($path)
    }
    elseif ($previousEntries[$path] -ne $currentEntries[$path]) {
        [void]$changedFiles.Add($path)
    }
}
foreach ($path in @($previousEntries.Keys | Sort-Object)) {
    if (-not $currentEntries.ContainsKey($path)) {
        [void]$removedFiles.Add($path)
    }
}
# Codewords route guidance only. Never run the workflow from this hook.
$sessionId = [string](Get-Field $hookInput 'session_id')
$deepDebug = $false
$finalClosure = $false
if ($eventName -eq 'UserPromptSubmit') {
    $prompt = [string](Get-Field $hookInput 'prompt')
    $deepDebug = $prompt -match '(?i)(^|\s)::deep-debug([\s.,;:!?]|$)'
    $finalClosure = $prompt -match '(?i)\A\s*::final-closure(?:[\s.,;:!?]|\z)'
}
# Unchanged ::deep-debug guidance is suppressed per session: a repeat in the
# SAME session stays silent, a new session re-reports. Rule-file changes are
# fingerprinted separately above, so changed rule state still re-reports.
$ddStatePath = Join-Path $stateDir ('RulesCheck-dd-' + $Client + '-' + (Get-ShortHash $cwd.ToLowerInvariant()) + '.txt')
$closureStatePath = $ddStatePath -replace 'RulesCheck-dd-', 'RulesCheck-closure-'
if ($finalClosure -and $sessionId -ne '') {
    try { if ([IO.File]::ReadAllText($closureStatePath).Trim() -eq $sessionId) { $finalClosure = $false } } catch { }
}
if ($deepDebug -and $sessionId -ne '' -and (Test-Path -LiteralPath $ddStatePath -PathType Leaf)) {
    try {
        if (([System.IO.File]::ReadAllText($ddStatePath)).Trim() -eq $sessionId) { $deepDebug = $false }
    }
    catch { }
}

$rulesMoved = ($firstRun -or $newFiles.Count -gt 0 -or $changedFiles.Count -gt 0 -or $removedFiles.Count -gt 0)
if (-not $rulesMoved -and -not $deepDebug -and -not $finalClosure -and $languageNote -eq '' -and $researchNote -eq '' -and $telegramNote -eq '' -and $tsAdvice -eq '') {
    exit 0
}

# ---- build the note ----
# Client-conditional NATIVE references and the single active skill policy.
# Both stay plain text in the note - this hook never executes them.
if ($Client -eq 'codex') {
    $policyName = 'skill-policy-codex-optimized.md'
    $ponytailRef = 'verified installed ponytail-audit (this client''s supported invocation)'
}
else {
    $policyName = 'skill-policy.md'
    $ponytailRef = '/ponytail:ponytail-audit (native)'
}
$lines = New-Object System.Collections.Generic.List[string]
if ($languageNote -ne '') { [void]$lines.Add($languageNote) }
if ($researchNote -ne '') { [void]$lines.Add($researchNote) }
if ($telegramNote -ne '') { [void]$lines.Add($telegramNote) }
if ($rulesMoved) {
    if ($firstRun) {
        [void]$lines.Add('RULES CHECK (' + $Client + '): first check; read FULL only the owners the router routes for THIS task; do not pre-read others:')
    }
    else {
        [void]$lines.Add('RULES CHECK (' + $Client + '): rules changed; read new/changed files BEFORE work:')
        foreach ($path in $newFiles) { [void]$lines.Add('- NEW: ' + $path) }
        foreach ($path in $changedFiles) { [void]$lines.Add('- CHANGED: ' + $path) }
        foreach ($path in $removedFiles) { [void]$lines.Add('- REMOVED: ' + $path + ' (no longer applies)') }
        if ($currentEntries.Count -gt 0) {
            [void]$lines.Add('Route complete registry by task:')
        }
    }
    foreach ($set in $ruleSets) {
        if ($set.Dir -eq '') { continue }
        $names = @($currentEntries.Keys |
            Where-Object { $_.StartsWith($set.Dir.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object |
            ForEach-Object { $_.Substring($set.Dir.TrimEnd('\').Length + 1) })
        if ($names.Count -gt 0) {
            [void]$lines.Add('- ' + $set.Label + ' (' + $set.Dir + '): ' + ($names -join ', '))
        }
    }
    # Canonical routing (E-01): exactly one skill policy for the detected client
    # and the strict-UTF-8 text default. Owner lists are the router's job (spec
    # 040): naming owners here made agents pre-read rules the task never needed.
    # These ride the same fingerprint gate, so they never repeat on an unchanged set.
    [void]$lines.Add('Skill policy routing: active client = ' + $Client + ' -> load ONLY ' + $policyName + ' as the skill policy; never load other.')
    [void]$lines.Add('UTF-8: explicit strict I/O, BOM separate. Exception: path/scope/encoding/reason/forcing system and compatibility proof.')
    # A " (N).md" filename is the browser-download shape of an uploaded copy -
    # canonical rule files never carry it, so flag it instead of trusting it.
    $suffixedNames = @($currentEntries.Keys | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Where-Object { $_ -match '\s\(\d+\)\.md$' } | Sort-Object -Unique)
    if ($suffixedNames.Count -gt 0) {
        [void]$lines.Add('WARNING: version-suffixed copies, NOT canonical; use installed canonical names:' + ($suffixedNames -join ', '))
    }
    [void]$lines.Add('Routed owners: read FULL first; "Rules applied" = read files.')
    # Stated up front so the closing gate is never a surprise at Stop.
    [void]$lines.Add($script:RulesRequirement)
}
if ($deepDebug) {
    [void]$lines.Add('RULES CHECK (' + $Client + '): BEFORE ::deep-debug read WORKFLOWS.md Deep Debug/skill-policy-deep-debug.md/CODEWORDS.md FULL, EVERY bug/phase.')
    [void]$lines.Add('- Bounded. End with # **DEEP DEBUG: COMPLETE** or # **DEEP DEBUG: BLOCKED**.')
    [void]$lines.Add('- Ledger first: verify/reject/defer/block each item; goal is human-only.')
    [void]$lines.Add('- ::multi-agent: independent streams, unified proof; no nesting.')
    [void]$lines.Add('After proof: ' + $ponytailRef + ' ONCE, safe cuts/targeted checks/final proof only.')
}
if ($finalClosure) {
    [void]$lines.Add('::final-closure: WORKFLOWS.md Final Project Closure FULL. End with # **FINAL CLOSURE: COMPLETE** or # **FINAL CLOSURE: BLOCKED**.')
}
if ($deepDebug -or $finalClosure) {
    [void]$lines.Add('Verdict: bold H1, plain LTR (no RLM/RLI/PDI), exactly two blank lines before and after.')
}

# ---- persist state, then report ----
try {
    # Create the directory only when something is actually going to be written.
    # Creating it first meant a project with no rule files - which writes nothing
    # and says nothing - still left Hook Maker state on the machine.
    $writesState = $rulesMoved -or (($deepDebug -or $finalClosure) -and $sessionId -ne '')
    if ($writesState -and -not (Test-Path -LiteralPath $stateDir -PathType Container)) {
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }
    if ($rulesMoved) {
        [System.IO.File]::WriteAllLines($statePath, [string[]]@($currentEntries.Values | Sort-Object))
    }
    if ($deepDebug -and $sessionId -ne '') {
        [System.IO.File]::WriteAllText($ddStatePath, $sessionId)
    }
    if ($finalClosure -and $sessionId -ne '') {
        [IO.File]::WriteAllText($closureStatePath, $sessionId)
    }
}
catch { }

if ($tsAdvice -ne '') { [void]$lines.Add($tsAdvice); $tsAdvice = '' }
$emit = Write-HookResult -EventName $eventName -Kind 'context' -Message ($lines.ToArray() -join "`n")
exit $emit.ExitCode
}
catch { if ($null -ne $gateReceipt) { $gateReceipt.Crashed = $true }; throw }
finally {
    if ($null -ne $gateReceipt) { Complete-StopGateReceipt $gateReceipt }
    if ($tsAdvice -ne '') { $null = Write-HookResult -EventName $eventName -Kind 'advisory' -Message $tsAdvice }
}
