# Skills-Check - prompt matching for the UserPromptSubmit shortlist.
#
# Dot-sourced by Skills-Check.ps1 from inside its UserPromptSubmit branch,
# exactly where this block used to sit. Dot-sourcing runs in the CALLER scope,
# so $stop, $tokens, $installedMatches, $libraryMatches, $bySource,
# $topInstalled and $topLibrary land where they always did, in the same order.
#
# Definitions and pure statements only - no "exit" lives in this file. An exit
# inside a dot-sourced script ends only that script: the caller keeps running
# and the process exit code is never set, so a gate moved out of an entry point
# would print its refusal and then allow through what it meant to block. The
# half that emits and exits stays in Skills-Check.ps1.
#
# Reads from the caller: $prompt, $byName, $index, $installedNames.

# ---- prompt-matched shortlist across all four sources -------------------
# The whole point of this branch: turn "there are 1200 skills somewhere" into
# "these are the ones THIS prompt is about, and here is the exact command for
# the ones that are not installed yet".
$stop = @('the', 'and', 'this', 'that', 'with', 'from', 'into', 'have', 'been', 'what', 'when',
    'where', 'which', 'there', 'their', 'would', 'should', 'could', 'about', 'because',
    'while', 'these', 'those', 'then', 'than', 'them', 'they', 'your', 'yours', 'just',
    'also', 'only', 'very', 'much', 'many', 'more', 'most', 'some', 'each', 'other',
    'over', 'under', 'after', 'before', 'again', 'still', 'even', 'ever', 'never',
    'please', 'thanks', 'does', 'done', 'need', 'want', 'make', 'made', 'here', 'must',
    # Ordinary software English that happens to BE some skills' own words. One such token
    # used to qualify a skill outright, which is how design and presentation skills attached
    # to a TypeScript refactor. Raising the score floor was measured and rejected: at 3 it
    # drops a true single-word match (a perfect hit on 'codeql' scores only 2) while still
    # admitting a name that collects 4 from two incidental words. Genericness separates
    # them, not the total.
    'create', 'created', 'file', 'files', 'folder', 'generate', 'generated', 'design',
    'report', 'update', 'delete', 'write', 'read', 'list', 'check', 'build', 'code', 'data',
    'text', 'name', 'line', 'page', 'view', 'open', 'close', 'send', 'load', 'save', 'find',
    'search', 'project', 'directory', 'command', 'script', 'agent', 'tool', 'skill', 'used',
    'apply', 'work', 'task', 'step')
$tokens = New-Object System.Collections.Generic.List[string]
# This hook's shortlist returns to it AS PROMPT TEXT whenever the 'Skills used:' line it
# demands is quoted back - by the user, by a reply-quote, or by a client that echoes the
# previous turn - and the names it just demanded then score highest and are demanded again.
# A prompt with no ASCII makes that total: the split keeps only [a-z0-9], so the quoted
# English names are the ONLY tokens left. Same reasoning as WHY THE MATCH IS ANCHORED at
# the top of this file, applied to the prompt. $prompt stays whole for the other branches.
$promptForMatching = [regex]::Replace([string]$prompt, '(?im)^[ \t]*Skills used:.*$', ' ')
foreach ($t in @([regex]::Split($promptForMatching.ToLowerInvariant(), '[^a-z0-9]+'))) {
    if ($t.Length -lt 4 -or $t.Length -gt 32) { continue }
    if ($stop -contains $t) { continue }
    if ($tokens.Contains($t)) { continue }
    [void]$tokens.Add($t)
    if ($tokens.Count -ge 14) { break }
}

# Score one piece of text against the prompt tokens. A word-for-word hit is
# worth more than a partial one, and a partial hit needs 5+ characters so
# that "test" cannot drag in every name containing "latest".
function Get-PromptMatchScore {
    param([string]$Leaf)
    $normalized = ($Leaf -replace '[^A-Za-z0-9]+', ' ').ToLowerInvariant().Trim()
    if ($normalized -eq '') { return 0 }
    $words = @($normalized.Split(' ') | Where-Object { $_ -ne '' })
    $score = 0
    foreach ($t in $tokens) {
        if ($words -contains $t) { $score += 2; continue }
        # A partial hit must START a word. Plain Contains() matched a token
        # anywhere inside one, so "engineering" pulled up "glycoengineering"
        # and every such folder became a suggestion for unrelated prompts.
        if ($t.Length -ge 5) {
            foreach ($w in $words) { if ($w.StartsWith($t)) { $score += 1; break } }
        }
    }
    return $score
}

# A skill is addressed by the name: in its SKILL.md, and what it is FOR is
# in the description. Scoring the folder alone missed every skill whose
# folder shares no token with the prompt, however exactly its description
# matched. The description is deliberately worth less than the name: it is
# long, so incidental words in it must not outrank a real name match.
function Get-SkillMatchScore {
    param([string]$Leaf, [string]$Name, [string]$Description)
    $score = Get-PromptMatchScore $Leaf
    if (-not [string]::IsNullOrWhiteSpace($Name)) {
        $nameScore = Get-PromptMatchScore $Name
        if ($nameScore -gt $score) { $score = $nameScore }
    }
    if (-not [string]::IsNullOrWhiteSpace($Description)) {
        $descText = ($Description -replace '[^A-Za-z0-9]+', ' ').ToLowerInvariant().Trim()
        $descWords = @($descText.Split(' ') | Where-Object { $_ -ne '' })
        $hits = 0
        foreach ($t in $tokens) { if ($descWords -contains $t) { $hits++ } }
        if ($hits -gt 2) { $hits = 2 }
        $score += $hits
    }
    return $score
}

$faRustPortSkill = '(?:' +
    (-join [char[]]@(0x0628,0x0627,0x0632,0x0646,0x0648,0x06CC,0x0633,0x06CC)) + '|' +
    (-join [char[]]@(0x067E,0x0648,0x0631,0x062A)) + '|' +
    (-join [char[]]@(0x062A,0x0628,0x062F,0x06CC,0x0644)) + '|' +
    (-join [char[]]@(0x0645,0x0647,0x0627,0x062C,0x0631,0x062A)) + '|' +
    (-join [char[]]@(0x0634,0x062A,0x0627,0x0628)) +
    ')[^\r\n]{0,80}' + (-join [char[]]@(0x0628,0x0647)) + '[ \t]+(?:' +
    (-join [char[]]@(0x0631,0x0627,0x0633,0x062A)) + '|rust\b)'
$isHotPathPort = $promptForMatching -match '(?i)\bfast-anything\b|\b(?:profil\w*|accelerat\w*|optimi[sz]\w*|speed[ \t]+up|port\w*)\b[^.\r\n]{0,100}\b(?:hot[- ]?path|hot(?:test)?[ \t]+(?:pure[ \t]+)?functions?|hotspots?|pure[ \t]+functions?)\b'
$isRustTargetPort = ($promptForMatching -match ('(?i)(\brust-anything\b|\b(?:port\w*|rewrit\w*|migrat\w*|convert\w*|translat\w*|accelerat\w*|speed[ \t]+up)\b[^\r\n]{0,80}\b(?:to|in|into)[ \t]+rust\b|\brust[ \t]+(?:port|rewrite|migration)\b|' + $faRustPortSkill + ')'))
if ($isHotPathPort -and $promptForMatching -notmatch '(?i)\brust-anything\b|\b(?:rewrite|port)\b[^.\r\n]{0,60}\b(?:entire|whole|full)\s+(?:app|module|project|service)\b') { $isRustTargetPort = $false }
$isNonRustCodePort = (-not $isRustTargetPort) -and ($promptForMatching -match '(?i)(\btranslate-programming-language\b|\b(?:port\w*|rewrit\w*|migrat\w*|convert\w*|translat\w*)\b[^\r\n]{0,80}\b(?:to|into)[ \t]+(?:python|typescript|javascript|node(?:\.js)?|go|golang|java|kotlin|swift|c#|csharp|dotnet|c\+\+|cpp|ruby|php|dart)\b)')

$installedMatches = New-Object System.Collections.Generic.List[object]
$libraryMatches = New-Object System.Collections.Generic.List[object]
if ($tokens.Count -gt 0 -or $isRustTargetPort -or $isNonRustCodePort) {
    foreach ($key in $byName.Keys) {
        $entryObj = $byName[$key]
        if ($null -ne $entryObj.PSObject.Properties['Status'] -and $entryObj.Status -eq 'disabled') { continue }
        $entryName = [string]$entryObj.Name
        if ($null -ne $entryObj.PSObject.Properties['Explicit'] -and $entryObj.Explicit -eq '1') {
            $explicitPat = '(?i)(?:^|\s)/' + [regex]::Escape($entryName) + '(?:\b|$)'
            if ($promptForMatching -notmatch $explicitPat) { continue }
        }
        if ($entryName -ieq 'fast-anything') {
            if (-not $isHotPathPort) { continue }
            $s = 12
        }
        elseif ($entryName -ieq 'rust-anything') {
            if (-not $isRustTargetPort) { continue }
            $s = 12
        }
        elseif ($entryName -ieq 'translate-programming-language') {
            if ($isRustTargetPort -or (-not $isNonRustCodePort -and $promptForMatching -notmatch '(?i)\bprogramming[- ]language\b')) { continue }
            $s = [math]::Max(10, (Get-PromptMatchScore $entryName))
        }
        else { $s = Get-PromptMatchScore $entryName }
        if ($s -gt 0) { [void]$installedMatches.Add([pscustomobject]@{ Name = $entryName; Score = $s; Where = ((@($byName[$key].Sources) | Sort-Object) -join '+') }) }
    }
    # A description-only hit does NOT qualify an INSTALLED skill. One incidental
    # word in a long description used to admit one, which is how a statistics
    # skill and a design-tool skill attached to a prompt about a messaging
    # integration - and an installed skill that is offered must then be
    # ACCOUNTED FOR at Stop, so noise here costs the agent real turns.
    #
    # The LIBRARY loop below is deliberately NOT tightened the same way. A
    # library match is a suggestion to import, never gated (see the note at
    # the top of _skillstop.ps1), so finding one by its description costs
    # nothing and is the whole point: a skill whose folder shares no token
    # with the prompt is invisible without it. Accountability is what makes
    # the difference, not the scoring.
    foreach ($p in $index.Plugin) {
        # A disabled skill cannot be loaded and an explicit-only one is never
        # chosen by the model; shortlisting either would make the Stop gate
        # demand an invocation the client does not allow.
        if (-not (Test-SkillCandidate $p)) { continue }
        $pLeaf = [string]$p.Leaf
        if ($pLeaf -ieq 'rust-anything' -or [string]$p.Name -ieq 'rust-anything') {
            if (-not $isRustTargetPort) { continue }
            $s = 12
        }
        elseif ($pLeaf -ieq 'translate-programming-language' -or [string]$p.Name -ieq 'translate-programming-language') {
            if ($isRustTargetPort -or (-not $isNonRustCodePort -and $promptForMatching -notmatch '(?i)\bprogramming[- ]language\b')) { continue }
            $s = [math]::Max(10, (Get-SkillMatchScore -Leaf $p.Leaf -Name $p.Name -Description $p.Description))
        }
        elseif ($pLeaf -ieq 'fast-anything') {
            if (-not $isHotPathPort) { continue }
            $s = 12
        }
        elseif ($p.Invocation -eq 'persian-writing:persian-writing' -and $promptForMatching -match '(?i)\b(?:persian|farsi)\b[^.\r\n]{0,48}\b(?:text|(?:bot |ui )?copy|prose|doc(?:ument)?s?|writ\w*|translat\w*)\b|[\u0600-\u06ff]{3}[^\r\n]{0,30}[\u0600-\u06ff]{3}') {
            $s = 12
        }
        elseif ($p.Invocation -eq 'numera-comic-builder:numera-comic-builder' -and
                $promptForMatching -match '(?i)\b(?:adapt|turn|convert)\w*\b[^.\r\n]{0,100}\b(?:into|to)\s+(?:an?\s+)?(?:english\s+)?(?:comic|manga|webtoon)\b') {
            $s = 12
        }
        elseif ($p.Invocation -eq 'numera-comic-colorizer:numera-comic-colorizer' -and
                $promptForMatching -match '(?i)\bcolori[sz]\w*\b[^\r\n]{0,80}\b(?:comics?|manga|manhwa|manhua)\b|\b(?:comics?|manga|manhwa|manhua)\b[^\r\n]{0,80}\bcolori[sz]\w*\b') {
            $s = 12
        }
        elseif ($p.Invocation -eq 'numera-video-sub-finder:numera-video-sub-finder' -and
                $promptForMatching -match '(?i)\b(?:burn(?:ed|t)[ -]in|hard[- ]?coded|hard)[ -]+(?:video[ -]+)?subtitles?\b|\bnvsf(?:-(?:doctor|extract|project|queue))?\b') {
            $s = 12
        }
        else {
            $identitySignal = [math]::Max((Get-PromptMatchScore $p.Leaf), (Get-PromptMatchScore $p.Name))
            if ($identitySignal -le 0) { continue }
            $s = Get-SkillMatchScore -Leaf $p.Leaf -Name $p.Name -Description $p.Description
        }
        if ($s -gt 0) { [void]$installedMatches.Add([pscustomobject]@{ Name = [string]$p.Invocation; Score = $s; Where = [string]$p.Source; Path = $p.Path; InstallationKey = [string](Get-Field $p 'InstallationKey'); Version = [string]$p.Version }) }
    }
    foreach ($l in $index.Library) {
        # Already available somewhere: importing it again is noise, and
        # suggesting an install the policy would have to authorize is worse.
        if ($installedNames.ContainsKey(([string]$l.Leaf).ToLowerInvariant())) { continue }
        if ([string]$l.Leaf -ieq 'translate-programming-language' -and $isRustTargetPort) { continue }
        if ([string]$l.Leaf -ieq 'rust-anything' -and -not $isRustTargetPort) { continue }
        $s = $(if ([string]$l.Leaf -ieq 'rust-anything' -and $isRustTargetPort) { 12 } else { Get-SkillMatchScore -Leaf $l.Leaf -Name $l.Name -Description $l.Description })
        if ($s -gt 0) { [void]$libraryMatches.Add([pscustomobject]@{ Name = $l.Leaf; Score = $s; Path = $l.Path }) }
    }
}
# Dozens tie at a low score, and settling that by name ranks a skill by where it falls in
# the alphabet - the whole reason unrelated plugin skills surfaced. Prefer what this
# project installed over what a plugin happens to ship.
$bySource = { if ($_.Where -match 'project') { 0 } elseif ($_.Where -match 'global') { 1 } else { 2 } }
$topInstalled = @($installedMatches | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = $bySource }, @{ Expression = 'Name' } | Select-Object -First 6)
$topLibrary = @($libraryMatches | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Name' } | Select-Object -First 5)
