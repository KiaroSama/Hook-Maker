# Writing-Voice-Check - the voice of WRITTEN text (steering V83-V84, spec 041).
# Dot-sourced; definitions only, no exit.
#
# The Stop gate judges the reply language. The rule also covers what the agent
# writes for people to read: docs and READMEs, commit and PR prose. Their
# language can differ from the reply's (a Persian chat that writes an English
# README needs `humanizer`, not `persian`). This file names, ADVISORY only, a
# language found in prose files written or commit/PR text sent after the last
# compaction whose skill was not loaded since then. Code is never judged.

$script:VoiceProseFile = '(?i)\.(md|mdx|markdown|txt|rst|adoc|html?)$'
$script:VoiceReadBytes = 65536
$script:VoiceCommitPattern = '(?i)\bgit\s+commit\b|\bgh\s+(pr|issue|release)\s+(create|edit|comment)\b'

# The human text of a commit/PR command: -m/--message/--title/--body/--notes
# values and here-doc bodies. '' when the command carries none.
function Get-VoiceCommandProse {
    param([AllowEmptyString()][string]$Command)
    if ($Command -notmatch $script:VoiceCommitPattern) { return '' }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Command, '(?s)(?:-m|--message|--title|--body|--notes|-t|-b)\s+(?:"((?:[^"\\]|\\.)*)"|''([^'']*)'')')) {
        [void]$parts.Add($(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }))
    }
    foreach ($m in [regex]::Matches($Command, '(?s)<<-?\s*[''"]?(\w+)[''"]?\r?\n(.*?)\r?\n\s*\1\b')) { [void]$parts.Add($m.Groups[2].Value) }
    # Attribution trailers are fixed English text the user requires; not prose to judge.
    return ((@($parts) -join "`n") -replace '(?im)^\s*Co-Authored-By:.*$', '')
}

# Prose of a written file with code fences, inline code and links' URLs removed.
function Get-VoiceFileProse {
    param([Parameter(Mandatory = $true)][string]$Path)
    if ($Path -notmatch $script:VoiceProseFile -or -not [IO.File]::Exists($Path)) { return '' }
    $text = ''
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $buffer = New-Object byte[] ([int][Math]::Min([int64]$script:VoiceReadBytes, $stream.Length))
            $filled = 0
            while ($filled -lt $buffer.Length) { $n = $stream.Read($buffer, $filled, $buffer.Length - $filled); if ($n -le 0) { break }; $filled += $n }
            $text = [Text.Encoding]::UTF8.GetString($buffer, 0, $filled)
        }
        finally { $stream.Dispose() }
    }
    catch { return '' }
    return [regex]::Replace($text, '(?s)```.*?(```|$)|`[^`\r\n]*`|\]\([^)]*\)|https?://\S+|<[^>]+>', ' ')
}

# Router standing order (V94): code comments, docstrings and help text are prose
# too. Returns the comment/doc text an Edit/Write ADDED to a code file: line and
# block comments, Python docstrings, PowerShell comment-based help. Code is not.
$script:VoiceCodeFile = '(?i)\.(ps1|psm1|py|js|mjs|cjs|ts|tsx|jsx|rs|go|cs|java|kt|swift|c|h|cpp|hpp|rb|php|sh|bash|dart|sql)$'
function Get-VoiceCommentProse {
    param([AllowEmptyString()][string]$Path, [AllowEmptyString()][string]$Added)
    if ([string]::IsNullOrWhiteSpace($Added) -or $Path -notmatch $script:VoiceCodeFile) { return '' }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Added, '(?s)<#(.*?)#>|/\*(.*?)\*/|"""(.*?)"""')) { [void]$parts.Add($m.Value.Trim('<','#','>','/','*','"')) }
    foreach ($m in [regex]::Matches($Added, '(?m)^[ \t]*(?:#(?!!)|//|--)[ \t]?(.*)$')) { [void]$parts.Add($m.Groups[1].Value) }
    return (@($parts) -join "`n")
}

# @(languages) whose skill is not in $Loaded, from $Artifacts (@{ Kind; Value }).
# $Detect is the hook's own language detector, so both halves agree.
function Get-VoiceArtifactLanguages {
    param([object[]]$Artifacts, [Parameter(Mandatory = $true)][hashtable]$Loaded, [Parameter(Mandatory = $true)][scriptblock]$Detect, [string]$Cwd = '', [switch]$All)
    $found = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($Artifacts | Select-Object -Last 40)) {
        $prose = ''
        if ($item.Kind -eq 'write') {
            $path = [string]$item.Value
            if ($Cwd -ne '' -and -not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $Cwd $path }
            $added = [string](Get-Field $item 'Added')
            if ($path -match $script:VoiceCodeFile) { $prose = Get-VoiceCommentProse -Path $path -Added $added }
            else {
                if (-not $seen.Add($path)) { continue }
                $prose = Get-VoiceFileProse -Path $path
            }
        }
        else { $prose = Get-VoiceCommandProse -Command ([string]$item.Value) }
        if ([string]::IsNullOrWhiteSpace($prose)) { continue }
        $language = [string](& $Detect $prose)
        if ($language -ne '' -and ($All -or -not $Loaded[$language]) -and -not $found.Contains($language)) { [void]$found.Add($language) }
    }
    return @($found)
}

function Format-VoiceKeys {
    param([string[]]$Keys)
    return (($Keys | ForEach-Object { '`' + $_ + '`' }) -join ' + ')
}

# Self-contained Telegram bot context check so installed Writing-Voice-Check
# never depends on sibling hook directories. Bounded to root manifests (<=64 KB).
$script:VoiceTelegramPromptPattern = '(?i)telegram\s+bot|bot-clone|setMyCommands|BotCommandScopeChat|/language[^\r\n]{0,40}\bbot\b|telegram[^\r\n]{0,40}log\s+channel|sub-?user\s+bot'
$script:VoiceTelegramDepPattern = '(?i)teloxide|telegraf|grammy|aiogram|python-telegram-bot|pyTelegramBotAPI|node-telegram-bot-api|Telegram\.Bot|telebot|BotCommandScopeChat|setMyCommands'
function Test-VoiceTelegramBotContext {
    param([AllowEmptyString()][string]$Prompt, [AllowEmptyString()][string]$ProjectRoot)
    if (-not [string]::IsNullOrWhiteSpace($Prompt) -and $Prompt.Length -le 32768 -and ($Prompt -match $script:VoiceTelegramPromptPattern)) { return $true }
    if ([string]::IsNullOrWhiteSpace($ProjectRoot) -or -not (Test-Path -LiteralPath $ProjectRoot -PathType Container)) { return $false }
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('Cargo.toml', 'package.json', 'pyproject.toml', 'requirements.txt', 'go.mod')) {
        $f = Join-Path $ProjectRoot $name
        if (Test-Path -LiteralPath $f -PathType Leaf) { [void]$files.Add($f) }
    }
    try { foreach ($f in @([IO.Directory]::GetFiles($ProjectRoot, '*.csproj') | Select-Object -First 5)) { [void]$files.Add($f) } } catch { }
    foreach ($f in $files) {
        try {
            $fs = [IO.File]::Open($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try { $buf = New-Object byte[] 65536; $n = $fs.Read($buf, 0, $buf.Length) } finally { $fs.Dispose() }
            if ($n -gt 0 -and ([Text.Encoding]::UTF8.GetString($buf, 0, $n) -match $script:VoiceTelegramDepPattern)) { return $true }
        }
        catch { }
    }
    return $false
}
