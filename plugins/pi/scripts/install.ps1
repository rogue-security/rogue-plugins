# Rogue Security - Pi (pi.dev) installer for Windows. Same steps as install.sh:
#   1. the native bridge %USERPROFILE%\.rogue\bin\rogue-hook.exe, from the Rogue API, checked against
#      rogue-hook.json (kept when it already runs a version with Pi support);
#   2. %USERPROFILE%\.rogue\plugins\pi\plugin.json, the folder the extension passes as ROGUE_PLUGIN_ROOT;
#   3. the extension, as <agent dir>\extensions\rogue-security.js. The agent dir is
#      $env:PI_CODING_AGENT_DIR (~ expanded, as Pi does), else %USERPROFILE%\.pi\agent.
# A failed step throws; the extension is written last, so Pi never loads it without a bridge.
param([switch]$Uninstall, [switch]$Status)
$ErrorActionPreference = 'Stop'
$MinBridge = [version]'0.3.0'
$UserHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$AgentDir = if ($env:PI_CODING_AGENT_DIR) { $env:PI_CODING_AGENT_DIR } else { [IO.Path]::Combine($UserHome, '.pi', 'agent') }
if ($AgentDir -eq '~') { $AgentDir = $UserHome } elseif ($AgentDir -match '^~[\\/]') { $AgentDir = Join-Path $UserHome $AgentDir.Substring(2) }
# IsPathRooted also accepts drive-relative C:x and rooted \x, which depend on the current directory.
if ($AgentDir -notmatch '^([A-Za-z]:[\\/]|\\\\)') { throw "PI_CODING_AGENT_DIR must be an absolute path: $AgentDir" }
$Ext = [IO.Path]::Combine($AgentDir, 'extensions', 'rogue-security.js')
$Root = [IO.Path]::Combine($UserHome, '.rogue', 'plugins', 'pi')
$BinDir = [IO.Path]::Combine($UserHome, '.rogue', 'bin')
$Bin = Join-Path $BinDir 'rogue-hook.exe'
$Source = Split-Path -Parent $PSScriptRoot

function Get-Sha256([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-BridgeVersion {
    if (-not (Test-Path -LiteralPath $Bin -PathType Leaf)) { return $null }
    if ((Get-Item -LiteralPath $Bin).LinkType -or (Get-Item -LiteralPath $BinDir).LinkType -or (Get-Item -LiteralPath (Split-Path -Parent $BinDir)).LinkType) { return $null }
    $out = & $Bin --version 2>$null
    if ($LASTEXITCODE -eq 0 -and "$out" -match '^rogue-hook (\d+\.\d+\.\d+)$') { return [version]$Matches[1] }
    return $null
}
# Whether Pi's discovery skips Rogue's file: an extensions folder with its own entry point loads only
# that, and the folder's .gitignore, .ignore and .fdignore can leave the file out.
function Test-Shadowed {
    $d = Split-Path -Parent $Ext
    try { $entries = (Get-Content -LiteralPath (Join-Path $d 'package.json') -Raw -ErrorAction Stop | ConvertFrom-Json).pi.extensions } catch { $entries = $null }
    # Pi reads the list only when it is an array of strings.
    if ($entries -is [array] -and $entries.Count -and -not @($entries | Where-Object { $_ -isnot [string] }).Count) {
        $found = @($entries | ForEach-Object { [IO.Path]::GetFullPath([IO.Path]::Combine($d, $_)) } | Where-Object { Test-Path -LiteralPath $_ })
        if ($found.Count) { return -not ($found -contains [IO.Path]::GetFullPath($Ext)) }
    }
    if ((Test-Path -LiteralPath (Join-Path $d 'index.ts')) -or (Test-Path -LiteralPath (Join-Path $d 'index.js'))) { return $true }
    # gitignore rules for a file at the folder's root, in Pi's order; the last match wins.
    $ignored = $false
    foreach ($name in '.gitignore', '.ignore', '.fdignore') {
        $path = Join-Path $d $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        foreach ($line in Get-Content -LiteralPath $path) {
            $line = $line.TrimEnd()
            if (-not $line -or $line.StartsWith('#')) { continue }
            $negated = $line.StartsWith('!')
            if ($negated) { $line = $line.Substring(1) } elseif ($line.StartsWith('\')) { $line = $line.Substring(1) }
            $line = $line -replace '^/', '' -replace '^(\*\*/)+', ''
            if ($line.Contains('/')) { continue }
            if ('rogue-security.js' -like $line) { $ignored = -not $negated }
        }
    }
    return $ignored
}
$Shadowed = "Pi would skip ${Ext}: $(Split-Path -Parent $Ext) has its own entry point (index.ts, index.js or package.json pi.extensions), or an ignore file there leaves it out. Move that extension into its own folder or fix the ignore file, then run the installer again."
function Test-UsableBridge { $v = Get-BridgeVersion; return [bool]($v -and $v -ge $MinBridge) }

if ($Status) {
    if (-not (Test-UsableBridge)) { throw "No usable rogue-hook $MinBridge+ at $Bin (found: $(Get-BridgeVersion))." }
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'plugin.json') -PathType Leaf)) { throw "Missing $Root\plugin.json" }
    if (-not (Test-Path -LiteralPath $Ext -PathType Leaf)) { throw "Missing $Ext" }
    if ((Get-Sha256 $Ext) -ne (Get-Sha256 (Join-Path $Root 'rogue-security.js'))) { throw "$Ext was modified; run the installer again." }
    if (Test-Shadowed) { throw $Shadowed }
    Write-Output "Pi protection installed: $Ext, rogue-hook $(Get-BridgeVersion). Start a new pi session to verify live traffic."
    exit 0
}

if ($Uninstall) {
    Remove-Item -LiteralPath $Ext -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
    Write-Output "Removed Rogue's Pi extension. $Bin stays: other agents may use it."
    exit 0
}

if (Test-Shadowed) { throw $Shadowed }
# A linked folder would send the download through the link, to a bridge the extension refuses anyway.
foreach ($dir in (Split-Path -Parent $BinDir), $BinDir, [IO.Path]::Combine($UserHome, '.rogue', 'updates')) {
    if ((Test-Path -LiteralPath $dir) -and (Get-Item -LiteralPath $dir -Force).LinkType) { throw "$dir must be a folder, not a link." }
}

function Install-Bridge {
    $pin = [IO.File]::ReadAllText((Join-Path $Source 'rogue-hook.json')) | ConvertFrom-Json
    if (-not $pin.version) { throw 'This Pi plugin build pins no rogue-hook release.' }
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { 'arm64' } else { 'amd64' }
    $want = $pin.sha256."windows-$arch"
    if (-not $want) { throw "rogue-hook.json pins no sha256 for windows-$arch" }
    $key = $script:Key; $base = $script:Base
    $uri = "$($base.TrimEnd('/'))/api/v1/hooks/download?version=$($pin.version)&os=windows&arch=$arch"
    try {
        $answer = Invoke-RestMethod -Uri $uri -Headers @{ 'x-rogue-api-key' = $key } -TimeoutSec 30 -UseBasicParsing
    } catch {
        $code = [int]$_.Exception.Response.StatusCode
        # PowerShell 7 puts the body in ErrorDetails; Windows PowerShell 5.1 leaves it on the response stream.
        $body = "$($_.ErrorDetails.Message)"
        if (-not $body) { try { $body = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch {} }
        if ($code -eq 404 -and $body -match 'for this organization') {
            throw 'Rogue does not serve the rogue-hook binary to your organization yet. Ask Rogue support to turn it on, then retry.'
        }
        throw "The rogue-hook download failed ($code): $($_.Exception.Message)"
    }
    if (-not $answer.url) { throw 'The Rogue API sent no download URL.' }
    $updates = [IO.Path]::Combine($UserHome, '.rogue', 'updates')
    New-Item -ItemType Directory -Force -Path $updates, $BinDir | Out-Null
    # Staged on the same volume as the bridge, so the move is a rename.
    $tmp = Join-Path $updates "rogue-hook.pi.$PID.exe"
    try {
        Invoke-WebRequest -Uri $answer.url -OutFile $tmp -UseBasicParsing -TimeoutSec 120
        $got = Get-Sha256 $tmp
        if ($got -ne $want) { throw "rogue-hook sha256 mismatch: got $got, pinned $want." }
        if (-not (Test-RogueSigned $tmp)) { throw 'The downloaded rogue-hook is not signed by Rogue.' }
        if ("$(& $tmp --version 2>$null)" -ne "rogue-hook $($pin.version)") { throw 'The downloaded rogue-hook does not run on this machine.' }
        # A running bridge can be renamed away but not overwritten; other agents keep it if the swap fails.
        $old = Join-Path $updates "rogue-hook.old.$PID.exe"
        if (Test-Path -LiteralPath $Bin) { Move-Item -LiteralPath $Bin -Destination $old -Force }
        try {
            Move-Item -LiteralPath $tmp -Destination $Bin -Force
        } catch {
            if ((Test-Path -LiteralPath $old) -and -not (Test-Path -LiteralPath $Bin)) { Move-Item -LiteralPath $old -Destination $Bin -Force }
            throw
        }
        # A bridge older than 0.3.0 left a versioned layout whose self-update would put its old launcher
        # back over this one; without `current` the next self-update installs a fresh layout.
        Remove-Item -LiteralPath (Join-Path $BinDir 'current') -Force -ErrorAction SilentlyContinue
        # A copy still running stays until it exits; the next install removes it.
        Get-ChildItem -LiteralPath $updates -Filter 'rogue-hook.old.*.exe' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

# The bridge's own order: the first trusted file holding a key, else the environment. Without a
# key the bridge answers nothing, so Pi would look protected and not be.
. (Join-Path $PSScriptRoot 'env-file.ps1')
$Key = $null; $Base = $null
$systemEnv = if ($env:ROGUE_TEST_SYSTEM_ENV_FILE) { $env:ROGUE_TEST_SYSTEM_ENV_FILE } else { 'C:\ProgramData\rogue\env' }
foreach ($f in $systemEnv, (Join-Path $UserHome '.rogue-env')) {
    if (-not (Test-RogueEnvFileHasKey $f)) { continue }
    $lines = @(Read-RogueEnvFile $f)
    foreach ($line in $lines) {
        if ($line -match '^\s*(?:export\s+)?(ROGUE_API_KEY|ROGUE_BASE_URL)=["'']?([^"''\s]+)') {
            if ($Matches[1] -eq 'ROGUE_API_KEY') { $Key = $Matches[2] } else { $Base = $Matches[2] }
        }
    }
    if ($Key) { break }
    $Base = $null
}
# The bridge reads its URL from the file that holds the key, else its default.
if (-not $Key) { $Key = $env:ROGUE_API_KEY; $Base = $env:ROGUE_BASE_URL }
if (-not $Base) { $Base = 'https://api.rogue.security' }
if (-not $Key) { throw 'No ROGUE_API_KEY: run the Rogue installer with -ApiKey, or set it in %USERPROFILE%\.rogue-env.' }
# A bridge that already knows Pi stays: it updates itself.
if (-not (Test-UsableBridge)) { Install-Bridge }
if (-not (Test-UsableBridge)) { throw "rogue-hook at $Bin is not usable: it must be $MinBridge or newer." }

New-Item -ItemType Directory -Force -Path $Root, (Split-Path -Parent $Ext) | Out-Null
Copy-Item -LiteralPath (Join-Path $Source 'plugin.json'), (Join-Path $Source 'rogue-security.js') -Destination $Root -Force
# Pi loads every .js in its extensions folder, so the file appears complete, by rename.
$tmpExt = Join-Path (Split-Path -Parent $Ext) ".rogue-security.js.tmp-$PID"
Copy-Item -LiteralPath (Join-Path $Source 'rogue-security.js') -Destination $tmpExt -Force
Move-Item -LiteralPath $tmpExt -Destination $Ext -Force
Write-Output "Installed Rogue Security for Pi: $Ext (rogue-hook $(Get-BridgeVersion)). Start a new pi session, or /reload in a running one."
