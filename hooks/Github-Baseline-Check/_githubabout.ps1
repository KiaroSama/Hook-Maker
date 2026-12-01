function Get-GitHubAboutGap {
    param([string]$Repository)
    if ($env:GITHUB_BASELINE_SKIP_GH -eq '1' -or $Repository -notmatch '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$' -or
        $null -eq (Get-Command gh -ErrorAction SilentlyContinue)) { return }
    try {
        $response = Invoke-QuietCommand -FilePath gh -ArgumentList @('repo', 'view', $Repository, '--json', 'description,homepageUrl') `
            -TimeoutSeconds 3 -CaptureOutput -Environment @{ GH_HOST = 'github.com'; GH_PROMPT_DISABLED = '1' }
        if ($null -eq $response -or $response.ExitCode -ne 0) { return }
        $about = $response.Output | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $about -or $null -eq $about.PSObject.Properties['description'] -or
            $null -eq $about.PSObject.Properties['homepageUrl']) { return }
        $description = Get-Field $about 'description'
        $homepage = Get-Field $about 'homepageUrl'
        if (($null -ne $description -and $description -isnot [string]) -or ($null -ne $homepage -and $homepage -isnot [string])) { return }
        $expected = 'https://github.com/' + $Repository
        $gaps = @()
        if ([string]::IsNullOrWhiteSpace($description)) { $gaps += 'empty description' }
        if (-not [string]::Equals($homepage, $expected, [StringComparison]::OrdinalIgnoreCase)) { $gaps += 'Website must match the repo URL' }
        if ($gaps.Count -gt 0) {
            $message = '- GitHub About: ' + ($gaps -join '; ') + '. Run: gh repo edit ' + $Repository + ' --description "<text>" --homepage "' + $expected + '"'
            return $message
        }
    }
    catch { } # No verified metadata, no About finding.
}
