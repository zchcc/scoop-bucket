#Requires -Version 5.1
<#
.SYNOPSIS
    Checks this bucket for manifests already included in official Scoop buckets (Main/Extras).

.DESCRIPTION
    Duplicates are matched by upstream repository, not just by manifest name:
    extracts github.com/<owner>/<repo> from `url`, `architecture.*.url`, `autoupdate`,
    and `checkver`, then compares them with the official manifest repositories.

    - Same repository and same manifest name: treated as a duplicate and deleted locally.
    - Same repository but different manifest name: reported as a candidate only, not deleted.

    Also writes a Markdown body (-BodyFile) for the workflow pull request.
    Keep this file ASCII-only and UTF-8 without BOM: Scoop CI parses .ps1 files with
    Windows PowerShell 5.1 default encoding and rejects a UTF-8 BOM.

.PARAMETER BucketPath
    Bucket repository root. Defaults to the parent directory of this script's folder.

.PARAMETER OfficialPath
    Directory containing cloned official buckets (Main and Extras subdirectories).

.PARAMETER BodyFile
    Output path for the pull request body.

.PARAMETER SummaryFile
    GitHub Actions step summary file. Defaults to $env:GITHUB_STEP_SUMMARY; skipped if empty.

.PARAMETER DryRun
    Report only; do not delete manifests.

.EXAMPLE
    ./bin/check-duplicates.ps1 -OfficialPath ../official -DryRun

.EXAMPLE
    ./bin/check-duplicates.ps1 -OfficialPath ../official -BodyFile ./pr-body.md
#>
[CmdletBinding()]
param(
    [string] $BucketPath = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path,
    [Parameter(Mandatory = $true)]
    [string] $OfficialPath,
    [string] $BodyFile = (Join-Path ([IO.Path]::GetTempPath()) 'scoop-bucket-duplicates.md'),
    [string] $SummaryFile = $env:GITHUB_STEP_SUMMARY,
    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'

# Ensure UTF-8 console output when a console is attached
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }

function Get-ManifestUrls {
    param($Manifest)

    $candidates = @($Manifest.url)
    if ($Manifest.architecture) {
        foreach ($arch in $Manifest.architecture.PSObject.Properties) {
            $candidates += @($arch.Value.url)
        }
    }
    if ($Manifest.autoupdate) {
        $candidates += @($Manifest.autoupdate.url)
        if ($Manifest.autoupdate.architecture) {
            foreach ($arch in $Manifest.autoupdate.architecture.PSObject.Properties) {
                $candidates += @($arch.Value.url)
            }
        }
    }
    # Skip checkver when it is a string like "github" with no repository URL
    if ($Manifest.checkver -and $Manifest.checkver -isnot [string]) {
        $candidates += @($Manifest.checkver.github)
    }

    foreach ($url in $candidates) {
        if ($url -is [string] -and $url) { $url }
    }
}

function Get-RepoKeys {
    param([string[]] $Urls)

    $keys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($url in $Urls) {
        foreach ($match in [regex]::Matches($url, 'github\.com[/:]([^/?#]+)/([^/?#]+)')) {
            $repo = $match.Groups[2].Value -replace '\.git$', ''
            # Exclude non-repository paths such as github.com/<owner>/releases
            if ($repo -in @('releases', 'raw', 'blob', 'tree', 'archive')) { continue }
            [void] $keys.Add(('{0}/{1}' -f $match.Groups[1].Value, $repo))
        }
    }
    @($keys)
}

function Get-ManifestInfo {
    param([string] $Path, [string] $Bucket)

    $manifest = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    [pscustomobject] @{
        Name    = [IO.Path]::GetFileNameWithoutExtension($Path)
        Version = [string] $manifest.version
        Path    = $Path
        Bucket  = $Bucket
        Repos   = Get-RepoKeys (Get-ManifestUrls $manifest)
    }
}

function Write-Markdown {
    param([string] $Path, [string[]] $Lines)

    [IO.File]::WriteAllText($Path, ($Lines -join "`n"), [Text.UTF8Encoding]::new($false))
}

if (-not (Test-Path -LiteralPath $OfficialPath -PathType Container)) {
    throw "Official bucket directory not found: $OfficialPath"
}

# Index official manifests by upstream repository
$officialIndex = @{}
foreach ($bucketDir in Get-ChildItem -LiteralPath $OfficialPath -Directory) {
    $manifestDir = Join-Path $bucketDir.FullName 'bucket'
    if (-not (Test-Path -LiteralPath $manifestDir -PathType Container)) { continue }
    foreach ($file in Get-ChildItem -LiteralPath $manifestDir -Filter '*.json' -File) {
        $info = Get-ManifestInfo -Path $file.FullName -Bucket $bucketDir.Name
        foreach ($repo in $info.Repos) {
            if (-not $officialIndex.ContainsKey($repo)) { $officialIndex[$repo] = @() }
            $officialIndex[$repo] += $info
        }
    }
}

$localBucket = Join-Path $BucketPath 'bucket'
$duplicates = @()
$possible = @()
foreach ($file in Get-ChildItem -LiteralPath $localBucket -Filter '*.json' -File) {
    $local = Get-ManifestInfo -Path $file.FullName -Bucket $null
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($repo in $local.Repos) {
        if (-not $officialIndex.ContainsKey($repo)) { continue }
        foreach ($match in $officialIndex[$repo]) {
            if (-not $seen.Add(('{0}/{1}' -f $match.Bucket, $match.Name))) { continue }
            if ($match.Name -eq $local.Name) {
                $duplicates += [pscustomobject] @{ Local = $local; Official = $match }
            } else {
                $possible += [pscustomobject] @{ Local = $local; Official = $match; Repo = $repo }
            }
        }
    }
}
$duplicates = @($duplicates | Sort-Object { $_.Local.Name })
$possible = @($possible | Sort-Object { $_.Local.Name })

foreach ($dup in $duplicates) {
    $level = if ($DryRun) { 'DryRun: would remove' } else { 'Removed' }
    Write-Output "[$level] $($dup.Local.Name) $($dup.Local.Version) -> $($dup.Official.Bucket)/$($dup.Official.Name) $($dup.Official.Version)"
}
foreach ($item in $possible) {
    Write-Output "[Candidate] $($item.Local.Name) shares upstream $($item.Repo) with $($item.Official.Bucket)/$($item.Official.Name); name differs, kept"
}
if ($duplicates.Count -eq 0) {
    Write-Output 'No duplicate manifests found'
}

if (-not $DryRun) {
    foreach ($dup in $duplicates) {
        Remove-Item -LiteralPath $dup.Local.Path -Force
    }
}

$body = [System.Collections.Generic.List[string]]::new()
$body.Add('## Remove manifests already included in official Scoop buckets')
$body.Add('')
if ($duplicates.Count -gt 0) {
    $body.Add('The following manifests point to the same upstream repository as same-named manifests in official Scoop buckets and are removed by this PR.')
    $body.Add('')
    $body.Add('| Manifest | Local version | Official manifest | Official version |')
    $body.Add('| --- | --- | --- | --- |')
    foreach ($dup in $duplicates) {
        $body.Add("| ``$($dup.Local.Name)`` | $($dup.Local.Version) | ``$($dup.Official.Bucket.ToLower())/$($dup.Official.Name)`` | $($dup.Official.Version) |")
    }
    $body.Add('')
    $body.Add('After merging, install from the official bucket instead:')
    $body.Add('')
    $body.Add('```pwsh')
    foreach ($dup in $duplicates) {
        $body.Add("scoop uninstall zchcc/$($dup.Local.Name)")
        $body.Add("scoop install $($dup.Official.Bucket.ToLower())/$($dup.Official.Name)")
    }
    $body.Add('```')
} else {
    $body.Add('No duplicate manifests were found.')
}
if ($possible.Count -gt 0) {
    $body.Add('')
    $body.Add('### Candidates to review')
    $body.Add('')
    $body.Add('These manifests share an upstream repository with official manifests but have different names. They may be renamed duplicates and were not removed automatically:')
    $body.Add('')
    $body.Add('| Local manifest | Official manifest | Upstream repository |')
    $body.Add('| --- | --- | --- |')
    foreach ($item in $possible) {
        $body.Add("| ``$($item.Local.Name)`` | ``$($item.Official.Bucket.ToLower())/$($item.Official.Name)`` | ``$($item.Repo)`` |")
    }
}
$body.Add('')
$body.Add('> Generated periodically by `.github/workflows/duplicates.yml`; review before merging.')

Write-Markdown -Path $BodyFile -Lines $body
if ($SummaryFile) {
    Write-Markdown -Path $SummaryFile -Lines $body
}
