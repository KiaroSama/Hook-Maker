# Writing-Voice-Check - every human-readable reply is shaped by the voice skill
# of its language (global-writing-voice-rules.md): Persian -> both Persian skills,
# Russian -> `great-russian`, English -> `humanizer:humanizer`.
#
# ROLE: ADVISORY on SessionStart/UserPromptSubmit, GATE (blocks once) on Stop
# (global-hook-rules.md SS Hook Roles; spec 038). A hook cannot load a skill, so
# the duty is stated up front and then judged from what the COMPLETE transcript
# proves - a client-recorded Skill call (or a Read of the skill body, the route
# for clients without skill keys), never prose:
#   - the newest typed prompt decides the reply language (the reply follows the
#     user's typed language, never a skill/hook/summary language);
#   - a mapped language with no load of its skill after the last compaction
#     boundary is refused once. A load before a compaction is gone from the
#     model's context, which is why the rules say "load it again".
# Never refused: SubagentStop, no/partial/unreadable transcript, no typed
# prompt, or a language with no mapped skill. HOOK_ENFORCEMENT=advisory|off
# softens or disables the refusal like every other gate.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\_hooklib.ps1')
# Written prose and commit/PR text (spec 041): advisory.
. (Join-Path $PSScriptRoot '_voicefiles.ps1')

$hookInput = Read-HookInput
if ($null -eq $hookInput) { exit 0 }
$eventName = [string](Get-Field $hookInput 'hook_event_name')
if ([string]::IsNullOrWhiteSpace($eventName)) { $eventName = 'SessionStart' }
if ($eventName -notin @('SessionStart', 'UserPromptSubmit', 'Stop')) { exit 0 }

$config = Read-HookEnv (Join-Path $PSScriptRoot '.env')
$sessionId = [string](Get-Field $hookInput 'session_id')
$stateDir = Join-Path $env:LOCALAPPDATA 'HookMaker\state'
$voiceMap = @{
    persian = [ordered]@{'anthropic-skills:persian'='(?i)(?:^|[\\/])persian[\\/]SKILL\.md$'; 'persian-writing:persian-writing'='(?i)(?:^|[\\/])persian-writing[\\/](?:.*[\\/])?SKILL\.md$'}
    russian = @{'anthropic-skills:great-russian'='(?i)[\\/]great-russian[\\/]SKILL\.md$'}
    english = @{'humanizer:humanizer'='(?i)[\\/]humanizer[\\/](?:.*[\\/])?SKILL\.md$'}
}
$voiceNames = @{persian='Persian'; russian='Russian'; english='English'}
$persianKeys = Format-VoiceKeys @($voiceMap.persian.Keys)

# The script that dominates the typed text decides; a mixed or empty prompt
# returns '' so the previous decision stands. Russian lives here rather than in
# _replylanguage.ps1, whose consumers only know Persian and English.
function Get-VoiceLanguage {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    if ($Text -match '(?im)^[ \t-]*(?:WRITING VOICE CHECK|VOICE:|WRITING VOICE:)') { return '' }
    if ((Get-Command Test-InjectedPromptText -ErrorAction SilentlyContinue) -and (Test-InjectedPromptText $Text)) { return '' }
    $arabic = [regex]::Matches($Text, '[\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF\uFB50-\uFDFF\uFE70-\uFEFF]').Count
    $cyrillic = [regex]::Matches($Text, '[\u0400-\u04FF]').Count
    $latin = [regex]::Matches($Text, '[A-Za-z]').Count
    if ($arabic -gt $latin -and $arabic -gt $cyrillic) { return 'persian' }
    if ($cyrillic -gt $latin -and $cyrillic -gt $arabic) { return 'russian' }
    if ($arabic -eq 0 -and $cyrillic -eq 0 -and $latin -gt 0) { return 'english' }
    return ''
}

$note = 'Persian lines: prefix RLM (U+200F) + RLI (U+2067) before leading emoji or English; end with PDI (U+2069), including separate DONE: and REMAINING: paragraphs. Keep English-only lines plain LTR (no marks). Default font: Vazir (Vazirmatn).'
# ---- SessionStart: the mapping, and a reload duty after compact/resume -------
if ($eventName -eq 'SessionStart') {
    $note = 'WRITING VOICE: Persian (both): ' + $persianKeys + '; Russian: `anthropic-skills:great-russian`; English: `humanizer:humanizer`. Read global-writing-voice-rules.md FULL; load before prose. ' + $note
    $source = [string](Get-Field $hookInput 'source')
    if ($source -in @('compact', 'resume')) { $note += ' Session ' + $(if ($source -eq 'compact') { 'compacted' } else { 'resumed' }) + ': reload voice skill now.' }
    $emit = Write-HookResult -EventName $eventName -Kind 'context' -Message $note
    exit $emit.ExitCode
}

# ---- UserPromptSubmit: name the skill once per session and language ---------
if ($eventName -eq 'UserPromptSubmit') {
    if ($config.ContainsKey('PROMPT_REMINDER') -and [string]$config['PROMPT_REMINDER'] -eq '0') { exit 0 }
    if ($sessionId -eq '') { exit 0 }
    $prompt = [string](Get-Field $hookInput 'prompt')
    $language = Get-VoiceLanguage $prompt
    if ($language -eq '') { exit 0 }
    $seenPath = Join-Path $stateDir ('WritingVoiceCheck-seen-' + (Get-ShortHash $sessionId) + '.txt')
    $seen = ''
    try { if ([IO.File]::Exists($seenPath)) { $seen = [IO.File]::ReadAllText($seenPath) } } catch { }
    if ((',' + $seen + ',').Contains(',' + $language + ',')) { exit 0 }
    try { [void][IO.Directory]::CreateDirectory($stateDir); [IO.File]::WriteAllText($seenPath, ($(if ($seen -eq '') { $language } else { $seen.Trim() + ',' + $language }))) }
    catch { exit 0 }    # an unrecordable once-marker must not become a per-prompt note
    $message = 'VOICE: reply in ' + $voiceNames[$language] + ' -> Skill ' + (Format-VoiceKeys @($voiceMap[$language].Keys)) + ' before first sentence; reload after compaction.'
    if ($language -eq 'persian') { $message += ' ' + $note }
    if (Test-VoiceTelegramBotContext -Prompt $prompt -ProjectRoot ([string](Get-Field $hookInput 'cwd'))) {
        $message += ' Telegram log channels stay English-only.'
        if ($language -ne 'persian') { $message += ' Persian bot copy: both ' + $persianKeys + '.' }
    }
    $emit = Write-HookResult -EventName $eventName -Kind 'context' -Message $message
    exit $emit.ExitCode
}

# ---- Stop: the reply language's skill must be loaded since the last compaction
$gateReceipt = if (Get-Command Start-StopGateReceipt -ErrorAction SilentlyContinue) { Start-StopGateReceipt -HookInput $hookInput -HookName 'Writing-Voice-Check' } else { $null }
try {
    if ((Get-Command Test-StopStandDown -ErrorAction SilentlyContinue) -and (Test-StopStandDown -HookInput $hookInput -HookName 'Writing-Voice-Check')) { exit 0 }
    if (-not $script:EvidenceLibReady) { exit 0 }
    $maxBytes = 20000000
    if ($config.ContainsKey('MAX_TRANSCRIPT_BYTES')) {
        $parsed = 0
        if ([int]::TryParse([string]$config['MAX_TRANSCRIPT_BYTES'], [ref]$parsed) -and $parsed -ge 100000) { $maxBytes = $parsed }
    }
    $evidence = Get-TranscriptToolEvidence -Path ([string](Get-Field $hookInput 'transcript_path')) -MaxBytes $maxBytes
    # Partial means the load may sit in the unread part: unknown, silent.
    if (-not $evidence.Ok -or $evidence.Partial) { exit 0 }

    $language = ''; $compactions = 0
    $loaded = @{}
    $artifacts = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($evidence.Events)) {
        if ($item.Kind -eq 'prompt') { $detected = Get-VoiceLanguage ([string]$item.Value); if ($detected -ne '') { $language = $detected } }
        elseif ($item.Kind -eq 'compact') { $compactions++; $loaded.Clear(); $artifacts.Clear() }
        elseif ($item.Kind -eq 'write' -or ($item.Kind -eq 'shell' -and [string]$item.Value -match $script:VoiceCommitPattern)) { [void]$artifacts.Add($item) }
        elseif ($item.Kind -eq 'skill' -or $item.Kind -eq 'read') {
            $value = [string]$item.Value
            foreach ($map in $voiceMap.Values) {
                foreach ($key in $map.Keys) {
                    if ($item.Kind -eq 'skill') {
                        $bare = ($key -split ':')[-1]
                        if ($value -ieq $key -or $value -ieq $bare) { $loaded[$key] = $true }
                    }
                    elseif ($value -match $map[$key]) { $loaded[$key] = $true }
                }
            }
        }
    }
    $missing = @{}; $languageLoaded = @{}
    foreach ($lang in $voiceMap.Keys) {
        $missing[$lang] = @($voiceMap[$lang].Keys | Where-Object { -not $loaded[$_] })
        $languageLoaded[$lang] = $missing[$lang].Count -eq 0
    }

    $since = if ($compactions -gt 0) { 'the last compaction' } else { 'start' }
    # Written-text languages: agent-private folders are not judged; the reply
    # language is the gate's, so it is not repeated here.
    $artifactNote = ''
    $cwdText = [string](Get-Field $hookInput 'cwd')
    if (Get-Command Get-VoiceArtifactLanguages -ErrorAction SilentlyContinue) {
        $public = @($artifacts | Where-Object { $_.Kind -ne 'write' -or [string]$_.Value -notmatch '(?i)(^|[\\/])(\.ai|\.claude|\.codex|\.agents|plans)[\\/]' })
        $missingLangs = @(Get-VoiceArtifactLanguages -Artifacts $public -Loaded $languageLoaded -Detect ${function:Get-VoiceLanguage} -Cwd $cwdText | Where-Object { $_ -ne $language })
        $artifactKeys = @($missingLangs | Sort-Object | ForEach-Object { $missing[$_] })
        if ($artifactKeys.Count -gt 0 -and (Test-NewGateFingerprint -Name 'WritingVoiceFiles' -Cwd $cwdText -Fingerprint (Get-ShortHash ($sessionId + '|' + ($artifactKeys -join ',') + '|' + $compactions)))) {
            $artifactNote = 'VOICE (written text, incl. code comments/docstrings/help): ' + (@($missingLangs | ForEach-Object { $voiceNames[$_] + ' -> Skill ' + (Format-VoiceKeys $missing[$_]) }) -join '; ') + ' not loaded since ' + $since + '; load and re-check.'
        }
    }
    # Router standing order (V94): comment/doc prose added to CODE files is a
    # gate - blocks once when its voice skill was not loaded or omitted from Skills used:.
    if (Get-Command Get-VoiceCommentProse -ErrorAction SilentlyContinue) {
        $codeWrites = @($artifacts | Where-Object { $_.Kind -eq 'write' -and [string]$_.Value -match $script:VoiceCodeFile })
        $allCommentLangs = @(Get-VoiceArtifactLanguages -Artifacts $codeWrites -Loaded $languageLoaded -Detect ${function:Get-VoiceLanguage} -Cwd $cwdText -All)
        $skillsValue = $null
        if ($allCommentLangs.Count -gt 0 -and (Get-Command Get-TaskClosingEvidence -ErrorAction SilentlyContinue)) {
            $closingEv = Get-TaskClosingEvidence -HookInput $hookInput
            if ($null -ne $closingEv -and $closingEv.Known) {
                $skillsDecl = Test-ClosingDeclaration -Text ([string]$closingEv.Text) -LabelPattern 'Skills[ \t]+used'
                if ($skillsDecl.Present) { $skillsValue = [string]$skillsDecl.Value }
            }
        }
        $commentKeys = @(foreach ($lang in ($allCommentLangs | Sort-Object)) {
            foreach ($key in $voiceMap[$lang].Keys) {
                $bare = ($key -split ':')[-1]
                if (-not $loaded[$key] -or ($null -ne $skillsValue -and $skillsValue -notmatch ('(?i)(?<![\w-])' + [regex]::Escape($bare) + '(?![\w-])'))) { $key }
            }
        })
        if ($commentKeys.Count -gt 0) {
            $cfp = Get-ShortHash ($sessionId + '|comments|' + ($commentKeys -join ',') + '|' + $compactions + '|' + ($null -ne $skillsValue))
            if (Test-NewGateFingerprint -Name 'WritingVoiceComments' -Cwd $cwdText -Fingerprint $cfp) {
                $cmsg = 'WRITING VOICE CHECK: code comments/docstrings/help text need ' + (Format-VoiceKeys $commentKeys) + '. Load, re-check, list in "Skills used:".'
                exit (Write-StopBlockResult -HookInput $hookInput -HookName 'Writing-Voice-Check' -FindingFingerprint $cfp -EventName $eventName -Message $cmsg -Condition 'required-workflow').ExitCode
            }
        }
    }
    if ($language -eq '' -or $languageLoaded[$language]) {
        if ($artifactNote -ne '') { exit (Write-HookResult -EventName $eventName -Kind 'advisory' -Message $artifactNote).ExitCode }
        exit 0
    }

    # A different missing set or a new compaction re-arms the finding.
    $keys = Format-VoiceKeys $missing[$language]
    $fingerprint = Get-ShortHash ($sessionId + '|' + $keys + '|' + $compactions)
    if (-not (Test-NewGateFingerprint -Name 'WritingVoiceCheck' -Cwd ([string](Get-Field $hookInput 'cwd')) -Fingerprint $fingerprint)) {
        if ($artifactNote -ne '') { exit (Write-HookResult -EventName $eventName -Kind 'advisory' -Message $artifactNote).ExitCode }
        exit 0
    }
    $blockMessage = 'WRITING VOICE CHECK: replies are ' + $voiceNames[$language] + '; no ' + $keys + ' load since ' + $since + '. Load missing Skill keys (or SKILL.md) and re-check.'
    if ($artifactNote -ne '') { $blockMessage += "`n" + $artifactNote }
    $emit = Write-StopBlockResult -HookInput $hookInput -HookName 'Writing-Voice-Check' -FindingFingerprint $fingerprint -EventName $eventName -Message $blockMessage -Condition 'required-workflow'
    exit $emit.ExitCode
}
catch { if ($null -ne $gateReceipt) { $gateReceipt.Crashed = $true }; throw }
finally { if ($null -ne $gateReceipt) { Complete-StopGateReceipt $gateReceipt } }
