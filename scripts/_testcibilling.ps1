# The real Stop entry receives billing annotations, never local execution.
function New-BillTranscript {
    param([string]$Name, [string]$Text, [string]$Command)
    $records = @(
        @{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; name = 'Bash'; input = @{ command = $Command } }) } }
        @{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'text'; text = $Text }) } }
    )
    $path = Join-Path $Work ($Name + '.jsonl')
    [IO.File]::WriteAllLines($path, @($records | ForEach-Object { $_ | ConvertTo-Json -Depth 8 -Compress }), [Text.UTF8Encoding]::new($false))
    return $path
}

foreach ($visibility in @('private', 'public', 'unknown')) {
    [IO.File]::WriteAllText((Join-Path $MockDir 'visibility.txt'), $visibility)
    $session = 'bill-' + $visibility
    $transcript = New-BillTranscript $session 'CI did not run; local run passed.' 'pwsh -NoProfile -File scripts/Test-Engine.ps1'
    $extra = @{ session_id = $session; transcript_path = $transcript }
    $r = Fire -HookPath $CiHook -Cwd $ciBill -EventName Stop -Extra $extra
    $route = switch ($visibility) {
        private { 'sengi\.run.*circleci\.com.*Ask the operator' }
        public { 'GitHub-hosted.*Ask the operator' }
        unknown { 'Confirm.*visibility' }
    }
    Check ('V106 billing remains blocked: ' + $visibility) ($r.Out -match 'CI UNVERIFIED.*account-billing' -and $r.Out -match $route -and $r.Out -notmatch 'local run passed|final-tree guarded pass|execution verified') $r.Out
    if ($visibility -ne 'private') { Check ('V106 no private routing for ' + $visibility) ($r.Out -notmatch 'sengi\.run|circleci\.com') $r.Out }
    $r = Fire -HookPath $CiHook -Cwd $ciBill -EventName Stop -Extra $extra
    Check ('V106 no repeated billing notice: ' + $visibility) ([string]::IsNullOrWhiteSpace($r.Out)) $r.Out
}
