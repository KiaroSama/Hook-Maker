# The task record binds the current host prompt hash; only the client transcript
# supplies its human text. A stale prompt, tool result, or persisted allow flag
# cannot grant permission. Nothing from the transcript is written or echoed.
function Get-LocalCiConsent {
    param($HookInput, [string]$ProjectRoot)
    try {
        $scope = Get-TaskScope $HookInput
        if ($null -eq $scope) { return '' }
        $task = Read-TaskIdentityRecord $scope.Path
        if ($null -eq $task -or $task.phase -cne 'working' -or $task.client -cne $scope.Client -or $task.sessionId -cne $scope.Session) { return '' }
        if ($scope.Client -eq 'codex' -and ($task.dispatchId -ceq '' -or $task.dispatchId -cne [string](Get-Field $HookInput 'turn_id'))) { return '' }
        $path = [string](Get-Field $HookInput 'transcript_path')
        if (-not [IO.Path]::IsPathRooted($path)) { return '' }
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return '' }
        $stream = [IO.File]::Open($file.FullName, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $size = [int][Math]::Min(262144, $stream.Length)
            if ($size -eq 0) { return '' }
            $offset = $stream.Length - $size
            [void]$stream.Seek($offset, 'Begin')
            $bytes = New-Object byte[] $size
            $read = 0
            while ($read -lt $size) {
                $n = $stream.Read($bytes, $read, $size - $read)
                if ($n -eq 0) { return '' }
                $read += $n
            }
        }
        finally { $stream.Dispose() }
        $start = if ($offset -gt 0) { [Array]::IndexOf($bytes, [byte]10) + 1 } else { 0 }
        if ($offset -gt 0 -and $start -eq 0) { return '' }
        $lines = [Text.UTF8Encoding]::new($false, $true).GetString($bytes, $start, $size - $start).TrimStart([char]0xFEFF) -split '\r?\n'
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
            $record = $lines[$i] | ConvertFrom-Json -ErrorAction Stop
            $kind = [string](Get-Field $record 'type')
            if ($scope.Client -eq 'claude') {
                if ($kind -cne 'user') { continue }
                $message = Get-Field $record 'message'
                $text = Get-Field $message 'content'
                if ($null -ne (Get-Field $record 'toolUseResult') -or @($text | Where-Object { (Get-Field $_ 'type') -eq 'tool_result' }).Count -gt 0) { continue }
                if ((Get-Field $record 'isMeta') -eq $true -or (Get-Field $message 'isMeta') -eq $true -or
                    $null -ne (Get-Field $record 'source') -or $null -ne (Get-Field $record 'sourceToolAssistantUUID') -or
                    [string](Get-Field $message 'role') -cne 'user' -or [string](Get-Field $record 'sessionId') -cne $scope.Session -or
                    (Normalize-Path ([string](Get-Field $record 'cwd'))) -ine (Normalize-Path $ProjectRoot)) { return '' }
            }
            else {
                $payload = Get-Field $record 'payload'
                if ($kind -cne 'event_msg' -or [string](Get-Field $payload 'type') -cne 'user_message') { continue }
                $text = Get-Field $payload 'message'
            }
            if ($text -isnot [string]) {
                $parts = @($text)
                if ($parts.Count -ne 1 -or [string](Get-Field $parts[0] 'type') -cne 'text' -or $null -ne (Get-Field $parts[0] 'annotations')) { return '' }
                $text = Get-Field $parts[0] 'text'
            }
            if ($text -isnot [string] -or (Get-TaskPromptFingerprint $text) -cne $task.promptFingerprint) { return '' }
            if ($text -cmatch '^::allow-local-ci "([^"\r\n]+)" (test|build|ci)\r?\n?\z' -and [IO.Path]::IsPathRooted($Matches[1]) -and
                (Normalize-Path $Matches[1]) -ieq (Normalize-Path $ProjectRoot)) { return $Matches[2] }
            return ''
        }
    }
    catch { }
    return ''
}
