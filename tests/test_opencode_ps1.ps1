# OpenCode on Windows: install.ps1 writes the shim and the bridge under the OpenCode config folder, refuses an old
# rogue-hook, keeps the bridge env on reinstall, status and uninstall touch only Rogue's files, and the root
# installer detects OpenCode. With administrator rights it also checks the managed copy merged into opencode.jsonc.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'fake-exe-guard.ps1')
$script:fails = 0
$PsExe = (Get-Process -Id $PID).Path
$OnWindows = $PSVersionTable.PSVersion.Major -eq 5 -or $IsWindows
function Check { param([string]$Name, [scriptblock]$Test)
    $ok = $false; try { $ok = [bool](& $Test) } catch {}
    if ($ok) { Write-Host "ok   $Name" } else {
        Write-Host "FAIL $Name"; $script:fails++
        $out = Join-Path $H 'out'
        if (Test-Path -LiteralPath $out) { Get-Content -LiteralPath $out | ForEach-Object { Write-Host "     | $_" } }
    }
}
function Read-Text { param([string]$Path) [IO.File]::ReadAllText($Path) }
$H = Join-Path ([IO.Path]::GetTempPath()) ("opencode-ps1 ' home-" + [IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $H | Out-Null
$Bundle = Join-Path $H 'bundle'
Copy-Item -LiteralPath ([IO.Path]::Combine($Repo, 'plugins', 'opencode')) -Destination $Bundle -Recurse
$Pin = [regex]::Match((Read-Text (Join-Path $Bundle 'rogue-hook.json')), '"version"\s*:\s*"([0-9][0-9.]*)"').Groups[1].Value
function Run { param([string[]]$Arguments) $ErrorActionPreference = 'Continue'; & $PsExe -NoProfile -ExecutionPolicy Bypass -File ([IO.Path]::Combine($Bundle, 'scripts', 'install.ps1')) @Arguments *> (Join-Path $H 'out'); $LASTEXITCODE -eq 0 }
$env:USERPROFILE = $H
foreach ($name in 'ROGUE_API_KEY', 'ROGUE_BASE_URL', 'ROGUE_PLUGIN_ROOT', 'CLAUDE_PLUGIN_ROOT', 'OPENCODE_CONFIG_DIR', 'XDG_CONFIG_HOME') { [Environment]::SetEnvironmentVariable($name, $null) }
$env:OPENCODE_TEST_MANAGED_CONFIG_DIR = Join-Path $H 'managed'
$Config = [IO.Path]::Combine($H, '.config', 'opencode')
$Plugin = [IO.Path]::Combine($Config, 'plugins', 'rogue-security.js')
$Root = Join-Path $Config 'rogue-security'
$Bin = [IO.Path]::Combine($H, '.rogue', 'bin', 'rogue-hook.exe')
$VersionFile = Join-Path $H 'version'
$env:FAKE_VERSION_FILE = $VersionFile
# A stand-in rogue-hook that prints the version held in $env:FAKE_VERSION_FILE; self-update leaves it as is.
function New-FakeBin { param([string]$Path)
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    if ($OnWindows) {
        $src = "class P { static void Main(string[] a) { if (a.Length > 0 && a[0] == `"--version`") System.Console.WriteLine(System.IO.File.ReadAllText(System.Environment.GetEnvironmentVariable(`"FAKE_VERSION_FILE`")).Trim()); } }"
        Add-Type -TypeDefinition $src -OutputAssembly $Path -OutputType ConsoleApplication
    } else {
        [IO.File]::WriteAllText($Path, "#!/bin/sh`n[ `"`$1`" = --version ] && cat `"`$FAKE_VERSION_FILE`"`nexit 0`n")
        & chmod 755 $Path
    }
}
function Set-Version { param([string]$V) [IO.File]::WriteAllText($VersionFile, "rogue-hook $V`n") }
try {
    $env:ROGUE_INSTALL_LIB_ONLY = '1'
    . (Join-Path $Repo 'install.ps1')
    Remove-Item Env:ROGUE_INSTALL_LIB_ONLY
    $savedPath = $env:PATH; $env:PATH = Join-Path $H 'empty-path'
    Check 'no OpenCode detected in an empty profile' { -not (Test-OpenCodeInstalled) }
    $desktop = [IO.Path]::Combine($H, 'AppData', 'Local', 'Programs', 'OpenCode')
    New-Item -ItemType Directory -Force -Path $desktop | Out-Null
    Check 'the Desktop app marks an OpenCode install' { Test-OpenCodeInstalled }
    Remove-Item -LiteralPath $desktop
    New-Item -ItemType Directory -Force -Path $Config | Out-Null
    Check 'the config folder marks an OpenCode install' { Test-OpenCodeInstalled }
    $env:PATH = $savedPath

    New-FakeBin $Bin; Set-Version '0.0.1'
    Set-Version ''; [IO.File]::WriteAllText($VersionFile, '')
    Check 'a rogue-hook that prints no version: refused as none' { -not (Run @()) -and ((Read-Text (Join-Path $H 'out')) -replace '\s+', ' ').Contains('found: none') }
    Set-Version '0.0.1'
    Check 'an older rogue-hook: refused, nothing installed' { -not (Run @()) -and ((Read-Text (Join-Path $H 'out')) -replace '\s+', ' ').Contains('found: 0.0.1') -and -not (Test-Path -LiteralPath $Plugin) -and -not (Test-Path -LiteralPath $Root) }
    Set-Version $Pin
    $foreign = [IO.Path]::Combine($Config, 'plugins', 'mine.js')
    New-Item -ItemType Directory -Force -Path (Split-Path $foreign) | Out-Null
    [IO.File]::WriteAllText($foreign, '// mine')
    Check 'fresh install: shim and bridge' { (Run @()) -and (Read-Text $Plugin).Contains("const ID = `"rogue-security`"") -and (Test-Path -LiteralPath (Join-Path $Root 'plugin.json')) -and (Test-Path -LiteralPath ([IO.Path]::Combine($Root, 'scripts', 'env-file.ps1'))) }
    Check 'status passes' { (Run @('-Status')) -and (Read-Text (Join-Path $H 'out')).Contains("per user, rogue-hook $Pin") }
    Set-Version '99.0.0'
    [IO.File]::WriteAllText((Join-Path $Root 'env'), '# preserved credentials')
    Check 'a newer rogue-hook is accepted and reinstall keeps the bridge env' { (Run @()) -and (Read-Text (Join-Path $Root 'env')) -ceq '# preserved credentials' }
    New-Item -ItemType Directory -Path (Join-Path $Config '.rogue-security.lock') | Out-Null
    Check 'refuses while another install holds the lock, bridge intact' { -not (Run @()) -and (Run @('-Status')) }
    Remove-Item -Force -LiteralPath (Join-Path $Config '.rogue-security.lock')
    Check 'no staging leftovers' { @(Get-ChildItem -Force -LiteralPath $Config | Where-Object { $_.Name -like '.rogue-security.*' }).Count -eq 0 }
    Check 'uninstall removes only Rogue files' { (Run @('-Uninstall')) -and -not (Test-Path -LiteralPath $Plugin) -and -not (Test-Path -LiteralPath $Root) -and (Read-Text $foreign) -ceq '// mine' }
    Check 'status fails after uninstall' { -not (Run @('-Status')) }

    $env:OPENCODE_CONFIG_DIR = Join-Path $H 'custom opencode'
    Check 'OPENCODE_CONFIG_DIR wins' { (Run @()) -and (Test-Path -LiteralPath ([IO.Path]::Combine($env:OPENCODE_CONFIG_DIR, 'plugins', 'rogue-security.js'))) }
    Run @('-Uninstall') | Out-Null
    $env:OPENCODE_CONFIG_DIR = 'relative\opencode'
    Check 'a relative config folder is refused' { -not (Run @()) }
    Remove-Item Env:OPENCODE_CONFIG_DIR

    $admin = $OnWindows -and ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($admin) {
        $M = $env:OPENCODE_TEST_MANAGED_CONFIG_DIR
        New-Item -ItemType Directory -Force -Path $M | Out-Null
        # A binary already in place is reused only when it matches a pinned sha256; anything else would be downloaded.
        $managedBin = [IO.Path]::Combine($M, 'rogue-security', 'bin', 'rogue-hook.exe')
        New-FakeBin $managedBin
        $jsonc = Join-Path $M 'opencode.jsonc'
        $original = "{`n  // admin settings`n  `"model`": `"x`",`n  `"plugin`": [`"other`"]`n}`n"
        [IO.File]::WriteAllText($jsonc, $original)
        Run @() | Out-Null
        Check 'a planted binary that matches no pin is not reused' { -not (Run @('-Managed')) -and -not (Test-Path -LiteralPath ([IO.Path]::Combine($M, 'rogue-security', 'plugin'))) -and (Read-Text $jsonc) -ceq $original }
        Remove-Item -Recurse -Force -LiteralPath (Join-Path $M '.rogue-security.lock') -ErrorAction SilentlyContinue
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $managedBin).Hash.ToLowerInvariant()
        $pinFile = Join-Path $Bundle 'rogue-hook.json'
        [IO.File]::WriteAllText($pinFile, ([regex]::Replace((Read-Text $pinFile), '("windows-[a-z0-9]+"\s*:\s*")[0-9a-f]{64}', "`${1}$hash")))
        Check 'managed install merges into opencode.jsonc and removes the per-user copy' { (Run @('-Managed')) -and (Read-Text $jsonc).Contains('"./rogue-security/plugin", "other"') -and -not (Test-Path -LiteralPath $Plugin) }
        Check 'managed copy: rogue.managed id and its own binary' { (Read-Text ([IO.Path]::Combine($M, 'rogue-security', 'plugin', 'index.js'))).Contains('const ID = "rogue.managed"') -and (Test-Path -LiteralPath ([IO.Path]::Combine($M, 'rogue-security', 'bin', 'rogue-hook.exe'))) }
        Check 'managed status passes' { Run @('-Managed', '-Status') }
        Check 'the managed folder is owned by administrators' { (Get-Acl -LiteralPath $M).GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' }
        Check 'per-user install stands down under the managed copy' { (Run @()) -and -not (Test-Path -LiteralPath $Plugin) }
        Check 'managed uninstall restores the admin file' { (Run @('-Managed', '-Uninstall')) -and (Read-Text $jsonc) -ceq $original -and -not (Test-Path -LiteralPath (Join-Path $M 'rogue-security')) }
    } else {
        Write-Host 'skip managed checks (needs Windows administrator)'
    }
} finally {
    Remove-Item -Recurse -Force $H -ErrorAction SilentlyContinue
}
if ($script:fails) { Write-Host "$($script:fails) failed"; exit 1 }
Write-Host 'all OpenCode PowerShell tests passed'
