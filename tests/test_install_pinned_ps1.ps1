#!/usr/bin/env pwsh
# tests/test_install_pinned_ps1.ps1 - install.ps1 pinned to a release, in lockstep with
# tests/test_install_pinned_sh.sh. Each case pins a copy the way the release-signing
# workflow does (text substitution on the two lines) and loads its helpers through the
# ROGUE_INSTALL_LIB_ONLY seam. Die is replaced after each load so a stop is recorded
# instead of ending this process, and Invoke-PluginCli records the marketplace calls.
# The last section runs whole pinned copies as child processes through the Cursor install.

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

Write-Host '== a pinned install, run whole'
# Each pinned copy also gets, after its param block, an Invoke-WebRequest that serves the
# local Cursor archive and a tar that logs each extraction, and runs as a child process.
$fakes = @'
$ErrorActionPreference = 'Stop'
function Invoke-WebRequest { param([string]$Uri, [string]$OutFile) Add-Content -LiteralPath (Join-Path $env:USERPROFILE 'urls') $Uri; Copy-Item -LiteralPath $env:ROGUE_TEST_ARCHIVE -Destination $OutFile }
$realTar = (Get-Command tar -CommandType Application | Select-Object -First 1).Source
function tar { Add-Content -LiteralPath (Join-Path $env:USERPROFILE 'tar.log') "$args"; & $realTar @args }
'@
function Get-RunnableCopy {
    param([string]$Release, [string]$Pairs)
    $file = Get-PinnedCopy $Release $Pairs
    $text = [System.IO.File]::ReadAllText($file)
    $at = $text.IndexOf("`$ErrorActionPreference = 'Stop'")
    [System.IO.File]::WriteAllText($file, $text.Substring(0, $at) + $fakes + $text.Substring($at + "`$ErrorActionPreference = 'Stop'".Length))
    return $file
}
$cursorAsset = 'rogue-plugin-cursor.tar.gz'
$stage = Join-Path $work 'stage'
New-Item -ItemType Directory -Path ([System.IO.Path]::Combine($stage, 'cursor', '.cursor-plugin')) -Force | Out-Null
[System.IO.File]::WriteAllText([System.IO.Path]::Combine($stage, 'cursor', '.cursor-plugin', 'plugin.json'), '{}')
$cursorArchive = Join-Path $work $cursorAsset
& tar -czf $cursorArchive -C $stage cursor
$cursorGood = (Get-FileHash -LiteralPath $cursorArchive -Algorithm SHA256).Hash.ToLowerInvariant()
$exe = (Get-Process -Id $PID).Path
$onWindows = $env:OS -eq 'Windows_NT'
$names = 'USERPROFILE', 'HOME', 'LOCALAPPDATA', 'PATH', 'ROGUE_TEST_ARCHIVE', 'ROGUE_NON_INTERACTIVE', 'ROGUE_BASE_URL', 'ROGUE_API_KEY', 'GROK_HOME', 'CORTEX_HOME', 'SNOWFLAKE_HOME', 'XDG_CONFIG_HOME', 'OPENCODE_CONFIG_DIR', 'PI_CODING_AGENT_DIR'
function Invoke-Install {
    param([string]$Installer, [string]$Flags, [switch]$DetectCursor, [string[]]$Dirs = @())
    $ErrorActionPreference = 'Continue'
    $h = Join-Path $work ('home-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $h -Force | Out-Null
    foreach ($d in $Dirs) { New-Item -ItemType Directory -Path (Join-Path $h $d) -Force | Out-Null }
    if ($DetectCursor) { New-Item -ItemType Directory -Path (Join-Path $h '.cursor') -Force | Out-Null }
    $saved = @{}
    foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
    try {
        foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $null) }
        $env:USERPROFILE = $h; $env:HOME = $h; $env:LOCALAPPDATA = $h
        # No host agent CLIs on PATH, so only what the test sets up is detected.
        $env:PATH = if ($onWindows) { "$env:SystemRoot\System32;$env:SystemRoot" } else { '/usr/bin:/bin' }
        $env:ROGUE_TEST_ARCHIVE = $cursorArchive
        # No key, so nothing is validated; the base URL could not be reached anyway.
        $env:ROGUE_NON_INTERACTIVE = '1'; $env:ROGUE_BASE_URL = 'http://127.0.0.1:9'
        $flagArgs = @($Flags -split ' ' | Where-Object { $_ } | ForEach-Object { "-$_" })
        $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $Installer @flagArgs 2>&1 | Out-String
        $rc = $LASTEXITCODE
    } finally {
        foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) }
    }
    return @{
        Rc = $rc; Out = $out
        Installed = Test-Path -LiteralPath ([System.IO.Path]::Combine($h, '.cursor', 'plugins', 'local', 'rogue', '.cursor-plugin', 'plugin.json'))
        Extracted = Test-Path -LiteralPath (Join-Path $h 'tar.log')
        Urls = if (Test-Path -LiteralPath (Join-Path $h 'urls')) { ([System.IO.File]::ReadAllText((Join-Path $h 'urls'))).Trim() } else { '' }
    }
}

$r = Invoke-Install (Get-RunnableCopy 'r2099.01.01' "rogue-plugin-cortex.tar.gz=$other $cursorAsset=$cursorGood") 'Cursor'
Check 'a matching -Cursor install exits 0' 0 $r.Rc
Check '...downloads from the pinned release' "https://github.com/rogue-security/rogue-plugins/releases/download/r2099.01.01/$cursorAsset" $r.Urls
Check '...and installs the plugin' $true $r.Installed
$r = Invoke-Install (Get-RunnableCopy 'r2099.01.01' "$cursorAsset=$other") 'Cursor'
Check 'a mismatched -Cursor install exits non-zero' $true ($r.Rc -ne 0)
Check '...never extracts the archive' $false $r.Extracted
Check '...installs nothing' $false $r.Installed
Check '...names the mismatch' $true ($r.Out -like "*$cursorAsset does not match the SHA-256 pinned for release r2099.01.01*")
$noPair = Get-RunnableCopy 'r2099.01.01' "rogue-plugin-cortex.tar.gz=$cursorGood"
$r = Invoke-Install $noPair 'Cursor'
Check 'an explicit -Cursor without a pair exits non-zero' $true ($r.Rc -ne 0)
Check '...never extracts the archive' $false $r.Extracted
Check '...installs nothing' $false $r.Installed
Check '...names the refused agent' $true ($r.Out -like '*Rogue was not installed for: Cursor*')
foreach ($agent in 'Pi', 'OpenCode') {
    # The install folders each agent's detection accepts.
    $r = Invoke-Install $noPair $agent -Dirs '.pi/agent', '.config/opencode'
    Check "an explicit -$agent without a pair exits non-zero" $true ($r.Rc -ne 0)
    Check '...never extracts the archive' $false $r.Extracted
    Check '...names the refusal' $true ($r.Out -like "*rogue-plugin-$($agent.ToLowerInvariant()).tar.gz has no pinned SHA-256 in release r2099.01.01*")
    Check '...names the refused agent' $true ($r.Out -like "*Rogue was not installed for: $agent*")
}
$r = Invoke-Install $noPair '' -DetectCursor
Check 'an auto-detected Cursor without a pair is skipped and the run exits 0' 0 $r.Rc
Check '...never extracts the archive' $false $r.Extracted
Check '...names the refusal' $true ($r.Out -like "*$cursorAsset has no pinned SHA-256 in release r2099.01.01*")

$env:USERPROFILE = $prevProfile
$env:ROGUE_PLUGIN_VERSION = $prevVersion
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Host ''
if ($script:fails -eq 0) { Write-Host 'install.ps1 pinned release: all checks passed'; exit 0 }
Write-Host "install.ps1 pinned release: $($script:fails) failure(s)"; exit 1
