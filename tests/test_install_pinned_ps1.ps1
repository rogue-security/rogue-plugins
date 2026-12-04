#!/usr/bin/env pwsh
# tests/test_install_pinned_ps1.ps1 - install.ps1 pinned to a release, in lockstep with
# tests/test_install_pinned_sh.sh. Each case pins a copy the way the release-signing
# workflow does (text substitution on the two lines) and loads its helpers through the
# ROGUE_INSTALL_LIB_ONLY seam. Die is replaced after each load so a stop is recorded
# instead of ending this process, and Invoke-PluginCli records the marketplace calls.

$ErrorActionPreference = 'Stop'
$repo = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Split-Path -Parent $MyInvocation.MyCommand.Path), '..'))
$script:fails = 0
function Check {
    param([string]$Label, $Expected, $Actual)
    if ("$Expected" -ceq "$Actual") { Write-Host "  ok: $Label" }
    else { Write-Host "FAIL: $Label (expected [$Expected], got [$Actual])"; $script:fails++ }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('rogue-pinned-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$prevProfile = $env:USERPROFILE
$prevVersion = $env:ROGUE_PLUGIN_VERSION
$env:USERPROFILE = $work
$env:ROGUE_PLUGIN_VERSION = 'r1999.01.01'

$asset = 'rogue-plugin-muse.tar.gz'
$archive = Join-Path $work $asset
function New-Archive { [System.IO.File]::WriteAllText($archive, 'archive bytes') }
New-Archive
$good = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
$other = '0' * 64

$src = [System.IO.File]::ReadAllText((Join-Path $repo 'install.ps1'))
Check 'install.ps1 has one empty $RoguePinnedRelease line' 1 ([regex]::Matches($src, "(?m)^\`$RoguePinnedRelease = ''\r?$").Count)
Check 'install.ps1 has one empty $RoguePinnedSha256 line' 1 ([regex]::Matches($src, "(?m)^\`$RoguePinnedSha256 = ''\r?$").Count)

# The workflow's substitution, written to a file for the caller to dot-source.
function Get-PinnedCopy {
    param([string]$Release, [string]$Pairs)
    $text = $src.Replace("`$RoguePinnedRelease = ''", "`$RoguePinnedRelease = '$Release'").Replace(
        "`$RoguePinnedSha256 = ''", "`$RoguePinnedSha256 = '$Pairs'")
    $file = Join-Path $work ('install-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [System.IO.File]::WriteAllText($file, $text)
    return $file
}
function Invoke-Assert {
    try { Assert-ReleaseAsset $asset $archive; return 'passed' } catch { return $_.Exception.Message }
}
$env:ROGUE_INSTALL_LIB_ONLY = '1'

Write-Host '== pinned'
. (Get-PinnedCopy 'r2099.01.01' "rogue-plugin-cortex.tar.gz=$other $asset=$good")
function Die { param([string]$M) throw "DIE: $M" }
function Invoke-PluginCli { param([string]$Cli, [string[]]$CliArgs) $script:calls += "$Cli $($CliArgs -join ' ')"; @{ Output = ''; ExitCode = 0 } }
Check 'the pinned release beats ROGUE_PLUGIN_VERSION' `
    "https://github.com/rogue-security/rogue-plugins/releases/download/r2099.01.01/$asset" (Get-ReleaseAssetUrl $asset)
Check 'a matching archive passes' 'passed' (Invoke-Assert)
$script:calls = @()
foreach ($cli in 'claude', 'codex', 'copilot') { Add-AndRefreshMarketplace -Cli $cli -RefreshCommand 'update' -Marketplace 'm' }
Check 'claude adds the marketplace at the tag' 'claude plugin marketplace add rogue-security/rogue-plugins#r2099.01.01' $script:calls[0]
Check 'codex adds the marketplace with --ref' 'codex plugin marketplace add rogue-security/rogue-plugins --ref r2099.01.01' $script:calls[2]
Check 'copilot adds the marketplace at the tag' 'copilot plugin marketplace add rogue-security/rogue-plugins#r2099.01.01' $script:calls[4]

. (Get-PinnedCopy 'r2099.01.01' "$asset=$other")
function Die { param([string]$M) throw "DIE: $M" }
$result = Invoke-Assert
Check 'a mismatch stops the run' $true ($result -like "DIE: $asset does not match the SHA-256 pinned for release r2099.01.01*")
Check '...and removes the archive' $false (Test-Path -LiteralPath $archive)

New-Archive
. (Get-PinnedCopy 'r2099.01.01' "rogue-plugin-cortex.tar.gz=$good")
function Die { param([string]$M) throw "DIE: $M" }
Check 'an archive without a pair is refused' "$asset has no pinned SHA-256 in release r2099.01.01 - refusing it." (Invoke-Assert)
Check '...and removed' $false (Test-Path -LiteralPath $archive)

Write-Host '== unpinned (as shipped)'
New-Archive
. (Join-Path $repo 'install.ps1')
function Die { param([string]$M) throw "DIE: $M" }
function Invoke-PluginCli { param([string]$Cli, [string[]]$CliArgs) $script:calls += "$Cli $($CliArgs -join ' ')"; @{ Output = ''; ExitCode = 0 } }
Check 'ROGUE_PLUGIN_VERSION still picks the release' `
    "https://github.com/rogue-security/rogue-plugins/releases/download/r1999.01.01/$asset" (Get-ReleaseAssetUrl $asset)
$env:ROGUE_PLUGIN_VERSION = $null
Check 'without it, releases/latest' `
    "https://github.com/rogue-security/rogue-plugins/releases/latest/download/$asset" (Get-ReleaseAssetUrl $asset)
Check 'no hash check' 'passed' (Invoke-Assert)
$script:calls = @()
Add-AndRefreshMarketplace -Cli 'codex' -RefreshCommand 'upgrade' -Marketplace 'm'
Check 'the marketplace is the bare repo' 'codex plugin marketplace add rogue-security/rogue-plugins' $script:calls[0]

$env:ROGUE_INSTALL_LIB_ONLY = $null
$env:USERPROFILE = $prevProfile
$env:ROGUE_PLUGIN_VERSION = $prevVersion
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Host ''
if ($script:fails -eq 0) { Write-Host 'install.ps1 pinned release: all checks passed'; exit 0 }
Write-Host "install.ps1 pinned release: $($script:fails) failure(s)"; exit 1
