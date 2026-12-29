# Pi on Windows: install.ps1 keeps a bridge that knows Pi, writes the extension where Pi loads it,
# refuses without a key, and status and uninstall touch only Rogue's Pi files.
# The download path runs against a live API in the Windows e2e (rogue-test-coding-agents).
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$script:fails = 0
$PsExe = (Get-Process -Id $PID).Path
function Check { param([string]$Name, [scriptblock]$Test)
    $ok = $false; try { $ok = [bool](& $Test) } catch {}
    if ($ok) { Write-Host "ok   $Name" } else { Write-Host "FAIL $Name"; $script:fails++ }
}
if ($env:OS -ne 'Windows_NT') { Write-Host 'skip: Windows only'; exit 0 }
. (Join-Path $PSScriptRoot 'fake-exe-guard.ps1')

$H = Join-Path ([IO.Path]::GetTempPath()) ("pi-ps1 ' home-" + [IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $H | Out-Null
$Bundle = Join-Path $H 'bundle'
Copy-Item -LiteralPath ([IO.Path]::Combine($Repo, 'plugins', 'pi')) -Destination $Bundle -Recurse
$Bin = [IO.Path]::Combine($H, '.rogue', 'bin', 'rogue-hook.exe')
# A bridge that reports a version, as the real one does.
function New-Bridge { param([string]$Version)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Bin) | Out-Null
    Add-Type -OutputType ConsoleApplication -OutputAssembly $Bin -TypeDefinition "public static class P { public static void Main(string[] a) { System.Console.WriteLine(a.Length > 0 && a[0] == ""--version"" ? ""rogue-hook $Version"" : ""{}""); } }"
}
function Run { param([string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    & $PsExe -NoProfile -ExecutionPolicy Bypass -File ([IO.Path]::Combine($Bundle, 'scripts', 'install.ps1')) @Arguments *> $null
    $LASTEXITCODE -eq 0
}
$env:USERPROFILE = $H
$env:ROGUE_TEST_SYSTEM_ENV_FILE = Join-Path $H 'no-system-env'
foreach ($name in 'ROGUE_API_KEY', 'ROGUE_BASE_URL', 'PI_CODING_AGENT_DIR') { [Environment]::SetEnvironmentVariable($name, $null) }
$Ext = [IO.Path]::Combine($H, '.pi', 'agent', 'extensions', 'rogue-security.js')
try {
    New-Bridge '0.3.0'
    Check 'no key, no install' { -not (Run @()) -and -not (Test-Path -LiteralPath $Ext) }
    $env:ROGUE_API_KEY = 'rg_test'
    Check 'a bridge that knows Pi is kept and the extension is installed' {
        (Run @()) -and ((Get-FileHash $Ext).Hash -eq (Get-FileHash (Join-Path $Bundle 'rogue-security.js')).Hash) -and (Test-Path -LiteralPath ([IO.Path]::Combine($H, '.rogue', 'plugins', 'pi', 'plugin.json')))
    }
    Check '-Status passes' { Run @('-Status') }
    Add-Content -LiteralPath $Ext -Value '// changed'
    Check '-Status fails on a modified extension' { -not (Run @('-Status')) }
    Check '-Uninstall removes the extension and keeps the shared bridge' { (Run @('-Uninstall')) -and -not (Test-Path -LiteralPath $Ext) -and (Test-Path -LiteralPath $Bin) }
    $env:PI_CODING_AGENT_DIR = '~\custom pi'
    Check 'PI_CODING_AGENT_DIR with ~ is expanded as Pi does' { (Run @()) -and (Test-Path -LiteralPath ([IO.Path]::Combine($H, 'custom pi', 'extensions', 'rogue-security.js'))) }
    $env:PI_CODING_AGENT_DIR = 'relative\dir'
    Check 'a relative PI_CODING_AGENT_DIR is refused' { -not (Run @()) }
    $env:PI_CODING_AGENT_DIR = $null
    $Extensions = Split-Path -Parent $Ext
    Check 'reinstall for the entry-point checks' { Run @() }
    Set-Content -LiteralPath (Join-Path $Extensions 'other.js') -Value ''
    Set-Content -LiteralPath (Join-Path $Extensions 'package.json') -Value '{"pi":{"extensions":["./missing.js"]}}'
    Check '-Status passes when package.json lists no file that exists' { Run @('-Status') }
    Set-Content -LiteralPath (Join-Path $Extensions 'package.json') -Value '{"pi":{"extensions":["other.js"]}}'
    Check '-Status fails once a package.json entry point hides the extension' { -not (Run @('-Status')) }
    Remove-Item -LiteralPath (Join-Path $Extensions 'package.json') -Force
    Set-Content -LiteralPath (Join-Path $Extensions 'index.ts') -Value ''
    Check 'an index.ts that hides the extension fails the install' { -not (Run @()) }
    Set-Content -LiteralPath (Join-Path $Extensions 'package.json') -Value '{"pi":{"extensions":["other.js","./rogue-security.js"]}}'
    Check '-Status passes when package.json lists the extension' { Run @('-Status') }
    Remove-Item -LiteralPath (Join-Path $Extensions 'index.ts') -Force
    Set-Content -LiteralPath (Join-Path $Extensions 'package.json') -Value '{"pi":{"extensions":"other.js"}}'
    Check '-Status passes when pi.extensions is not an array' { Run @('-Status') }
    Set-Content -LiteralPath (Join-Path $Extensions 'package.json') -Value '{"pi":{"extensions":[null,"other.js"]}}'
    Check '-Status passes when pi.extensions is not all strings' { Run @('-Status') }
    Remove-Item -LiteralPath (Join-Path $Extensions 'package.json') -Force
    Set-Content -LiteralPath (Join-Path $Extensions '.gitignore') -Value '*.js'
    Check '-Status fails when an ignore file leaves the extension out' { -not (Run @('-Status')) }
    Set-Content -LiteralPath (Join-Path $Extensions '.fdignore') -Value '!rogue-security.js'
    Check '-Status passes when a later ignore file puts it back' { Run @('-Status') }
    Remove-Item -LiteralPath (Join-Path $Extensions '.gitignore'), (Join-Path $Extensions '.fdignore') -Force
    Remove-Item -LiteralPath $Bin -Force
    Remove-Item -LiteralPath (Join-Path $Bundle 'rogue-hook.json') -Force -ErrorAction SilentlyContinue
    Check 'with no bridge and no pin, nothing is installed' { -not (Run @()) }
} finally {
    Remove-Item -LiteralPath $H -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:fails) { Write-Host "$($script:fails) failed"; exit 1 }
Write-Host 'all Pi PowerShell tests passed'
