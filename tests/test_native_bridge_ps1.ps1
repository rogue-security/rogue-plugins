# tests/test_native_bridge_ps1.ps1 - the PowerShell half of the hand-off seam:
# native-bridge-install.ps1 downloads the pinned native bridge through a mock
# /api/v1/hooks/download, verifies it against the pin and installs it under the bridge dir;
# Invoke-RogueNativeHandoff then hands it the event with stdin, stdout, stderr and the exit code
# passed through. A stub stands in for the binary (a C# console app on Windows, a shell script
# elsewhere), so this runs under pwsh on any OS and under Windows PowerShell 5.1.
#
# On Windows the installer runs only a binary with our Authenticode signature, so the stub is signed
# with throwaway certificates that this run trusts machine-wide and removes: it needs administrator
# rights there.
#
#   pwsh -NoProfile -File tests/test_native_bridge_ps1.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'fake-exe-guard.ps1')
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$script:fails = 0
function Check {
    param([string]$Label, $Expected, $Actual)
    if ($Expected -ceq $Actual) { Write-Host "  ok: $Label" }
    else { Write-Host "FAIL: $Label (expected [$Expected], got [$Actual])"; $script:fails++ }
}
function Contains {
    param([string]$Label, [string]$Needle, [string]$Haystack)
    if ($Haystack -and $Haystack.Contains($Needle)) { Write-Host "  ok: $Label" }
    else { Write-Host "FAIL: $Label ([$Needle] not in [$Haystack])"; $script:fails++ }
}

$onWindows = -not ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows)
$shell = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell' }
$exe = if ($onWindows) { 'rogue-hook.exe' } else { 'rogue-hook' }
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('rogue-native-' + [guid]::NewGuid().ToString('N'))
# A space and an apostrophe, which the detached installer's command line must carry.
$plugin = Join-Path $work "it's a plugin"
$srv = Join-Path $work 'srv'
$sbHome = Join-Path $work 'home'
$binDir = Join-Path (Join-Path $sbHome '.rogue') 'bin'
New-Item -ItemType Directory -Force -Path $srv, $sbHome | Out-Null
Copy-Item -Recurse -LiteralPath (Join-Path $repo 'plugins/rogue') -Destination $plugin
Remove-Item -LiteralPath (Join-Path $plugin 'rogue-hook.json') -ErrorAction SilentlyContinue
$python = if ($onWindows) { 'python' } else { 'python3' }
# The mock picks a free port and reports it once listening.
$server = Start-Process $python -ArgumentList @((Join-Path $repo 'tests/native_bridge_server.py'), 0, $srv) -PassThru
$portFile = Join-Path $srv 'port'
foreach ($i in 1..100) { if ((Test-Path -LiteralPath $portFile) -or $server.HasExited) { break }; Start-Sleep -Milliseconds 100 }
if (-not (Test-Path -LiteralPath $portFile)) {
    if ($server.HasExited) { Write-Host "FAIL: mock server exited (code $($server.ExitCode)) before reporting its port" }
    else { Write-Host 'FAIL: mock server did not report its port within 10s' }
    if (-not $server.HasExited) { Stop-Process -Id $server.Id -Force }
    Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue
    exit 1
}
$port = [IO.File]::ReadAllText($portFile).Trim()
[IO.File]::WriteAllText((Join-Path $sbHome '.rogue-env'), "export ROGUE_API_KEY=test-key`nexport ROGUE_BASE_URL=http://127.0.0.1:$port`n")
if (-not $onWindows) { & chmod 600 (Join-Path $sbHome '.rogue-env') }

$script:certs = @{}
function Get-TestCertificate {
    param([string]$Name)
    if (-not $script:certs[$Name]) {
        $script:certs[$Name] = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=$Name, O=$Name" -CertStoreLocation Cert:\LocalMachine\My
        Set-TestTrust $script:certs[$Name] 'Add'
    }
    $script:certs[$Name]
}
function Set-TestTrust {
    param($Certificate, [ValidateSet('Add', 'Remove')][string]$Change)
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store 'Root', 'LocalMachine'
    $store.Open('ReadWrite')
    try { $store.$Change($Certificate) } finally { $store.Close() }
}

# The stub answers --version (never, with STUB_HANG), echoes its arguments, ROGUE_PLUGIN_ROOT and
# stdin, writes "err" to stderr and exits 2 when the first argument is "kiro" (the one family that
# denies by exit code). With STUB_SLEEP=<s> it first writes half an answer and sleeps; with
# STUB_EXIT=<n> it exits n after answering, as a crash would. On Windows STUB_RAN=<file> makes
# --version write that file.
# On Windows $Signer names the certificate it is signed with; '' leaves it unsigned.
function New-Stub {
    param([string]$Version, [string]$Signer = 'Qualifire inc.')
    $blob = Join-Path $srv 'blob'
    if ($onWindows) {
        $src = @"
using System; using System.IO; using System.Text;
public static class Stub {
    public static int Main(string[] a) {
        if (a.Length > 0 && a[0] == "--version") {
            var ran = Environment.GetEnvironmentVariable("STUB_RAN");
            if (!string.IsNullOrEmpty(ran)) File.WriteAllText(ran, "");
            if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("STUB_HANG"))) System.Threading.Thread.Sleep(30000);
            Console.Out.Write("rogue-hook $Version\n"); return 0;
        }
        var input = new MemoryStream(); Console.OpenStandardInput().CopyTo(input);
        var o = Console.OpenStandardOutput();
        var nap = Environment.GetEnvironmentVariable("STUB_SLEEP");
        if (!string.IsNullOrEmpty(nap)) {
            var part = Encoding.UTF8.GetBytes("{\"partial\":"); o.Write(part, 0, part.Length); o.Flush();
            System.Threading.Thread.Sleep(int.Parse(nap) * 1000);
        }
        var head = Encoding.UTF8.GetBytes("{\"native\":\"" + string.Join(" ", a) + " root=" + Environment.GetEnvironmentVariable("ROGUE_PLUGIN_ROOT").Replace("\\", "/") + "\",\"stdin\":");
        o.Write(head, 0, head.Length); var b = input.ToArray(); o.Write(b, 0, b.Length); o.WriteByte(125); o.Flush();
        if (a.Length > 0 && a[0] == "kiro") { Console.Error.Write("err"); return 2; }
        var code = Environment.GetEnvironmentVariable("STUB_EXIT");
        return string.IsNullOrEmpty(code) ? 0 : int.Parse(code);
    }
}
"@
        $out = Join-Path $work "stub-$Version.exe"
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            Add-Type -TypeDefinition $src -OutputAssembly $out -OutputType ConsoleApplication
        } else {
            # pwsh's Add-Type cannot build a console app, so Windows PowerShell 5.1 compiles it.
            $cs = Join-Path $work "stub-$Version.cs"
            [IO.File]::WriteAllText($cs, $src)
            & powershell.exe -NoProfile -NonInteractive -Command "Add-Type -TypeDefinition ([IO.File]::ReadAllText('$cs')) -OutputAssembly '$out' -OutputType ConsoleApplication"
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $out)) { throw "could not compile the stub with Windows PowerShell" }
        }
        if ($Signer) {
            $signed = Set-AuthenticodeSignature -LiteralPath $out -Certificate (Get-TestCertificate $Signer)
            if ($signed.Status -ne 'Valid') { throw "could not sign the stub: $($signed.StatusMessage)" }
        }
        Copy-Item -LiteralPath $out -Destination $blob -Force
    } else {
        $sh = "#!/bin/sh`n[ `"`$1`" = --version ] && [ -n `"`$STUB_HANG`" ] && exec sleep 30`n" +
            "[ `"`$1`" = --version ] && { echo `"rogue-hook $Version`"; exit 0; }`n" +
            "[ -n `"`$STUB_SLEEP`" ] && { printf '{`"partial`":'; sleep `"`$STUB_SLEEP`"; }`n" +
            "printf '{`"native`":`"%s %s root=%s`",`"stdin`":%s}' `"`$1`" `"`$2`" `"`$ROGUE_PLUGIN_ROOT`" `"`$(cat)`"`n" +
            "[ `"`$1`" = kiro ] && { printf err >&2; exit 2; }`nexit `"`${STUB_EXIT:-0}`"`n"
        [IO.File]::WriteAllText($blob, $sh)
    }
}
function Get-Sha { param([string]$Path) (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() }
function Set-Pin {
    param([string]$Version, [string]$Sha)
    $platforms = @('windows-amd64', 'windows-arm64', 'darwin-universal', 'linux-amd64', 'linux-arm64')
    $pairs = ($platforms | ForEach-Object { "    `"$_`": `"$Sha`"" }) -join ",`n"
    [IO.File]::WriteAllText((Join-Path $plugin 'rogue-hook.json'), "{`n  `"version`": `"$Version`",`n  `"sha256`": {`n$pairs`n  }`n}`n")
}

# Runs PowerShell code in a fresh process with the sandbox HOME; returns stdout, stderr and exit code.
function Invoke-Fresh {
    param([string]$Code, [string]$Stdin = '', [hashtable]$Env = @{})
    # As in the hooks: otherwise Windows PowerShell writes module-loading progress to the redirected stderr.
    $Code = "`$ProgressPreference = 'SilentlyContinue'; " + $Code
    $psi = New-Object System.Diagnostics.ProcessStartInfo $shell, ('-NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code)))
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['HOME'] = $sbHome
    $psi.EnvironmentVariables['USERPROFILE'] = $sbHome
    foreach ($k in 'ROGUE_NATIVE_BRIDGE_DIR', 'ROGUE_NATIVE_BRIDGE', 'ROGUE_NATIVE_BRIDGE_CLAUDE', 'ROGUE_HOOK_SOURCE', 'ROGUE_API_KEY', 'ROGUE_BASE_URL') {
        $psi.EnvironmentVariables.Remove($k)
    }
    $psi.EnvironmentVariables['ROGUE_NATIVE_BRIDGE_RETRY'] = '0'
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Write($Stdin); $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd(); $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return @{ Out = $out; Err = $err; Code = $p.ExitCode }
}
function Invoke-Handoff {
    param([string[]]$Arguments, [string]$Stdin = '', [hashtable]$Env = @{}, [string]$Settings = '@{}', [string]$Root = $plugin, [int]$BudgetMs = 10000)
    $argList = ($Arguments | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ','
    $lib = (Join-Path $Root 'scripts/native-bridge.ps1').Replace("'", "''")
    $code = ". ([scriptblock]::Create((Get-Content -Raw -LiteralPath '$lib'))); " +
        "Invoke-RogueNativeHandoff -Root '$($Root.Replace("'", "''"))' -Family $($Arguments[0]) -Arguments @($argList) -Settings $Settings -BudgetMs $BudgetMs -FailOpen '{}'; " +
        "[Console]::Out.Write('kept')"
    Invoke-Fresh -Code $code -Stdin $Stdin -Env $Env
}
function Invoke-Install {
    param([hashtable]$Env = @{})
    $installer = (Join-Path $plugin 'scripts/native-bridge-install.ps1').Replace("'", "''")
    [IO.File]::WriteAllText((Join-Path $srv 'requests'), '')
    Invoke-Fresh -Code "& ([scriptblock]::Create((Get-Content -Raw -LiteralPath '$installer'))) '$($plugin.Replace("'", "''"))'" -Env $Env | Out-Null
}
function Get-Installed { param([string]$Dir = $binDir) Test-Path -LiteralPath (Join-Path $Dir $exe) -PathType Leaf }
function Get-Staged { @(Get-ChildItem -Force -LiteralPath (Join-Path (Join-Path $sbHome '.rogue') 'updates') -ErrorAction SilentlyContinue).Count }
# Lets every identity write $Path (Everyone on Windows, group and other elsewhere), or restores it.
function Set-Exposed {
    param([string]$Path, [bool]$On)
    if (-not $onWindows) { & chmod $(if ($On) { 'go+w' } else { 'go-w' }) $Path; return }
    $acl = Get-Acl -LiteralPath $Path
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule ((New-Object System.Security.Principal.SecurityIdentifier 'S-1-1-0'), 'Write', 'Allow')
    if ($On) { $acl.AddAccessRule($rule) } else { [void]$acl.RemoveAccessRule($rule) }
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function Get-Log { $p = Join-Path (Join-Path $sbHome '.rogue') 'hook-binary.log'; if (Test-Path $p) { Get-Content -Raw $p } else { '' } }

try {
    Write-Host 'no pin: the script keeps the event, nothing is downloaded'
    New-Stub '0.1.0'
    Check 'kept' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
    Invoke-Install
    Check 'no request' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))

    Write-Host 'pin, binary missing: kept, and the detached download installs it'
    Set-Pin '0.1.0' (Get-Sha (Join-Path $srv 'blob'))
    Check 'kept while missing' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
    # The log line follows the rename, so wait for both.
    foreach ($i in 1..100) { if ((Get-Installed) -and (Get-Log).Contains('installed')) { break }; Start-Sleep -Milliseconds 100 }
    Check 'installed' $true (Get-Installed)
    Contains 'log reports install' 'rogue-hook 0.1.0: installed' (Get-Log)
    Contains 'lookup carries version' '/api/v1/hooks/download?version=0.1.0&os=' (Get-Content -Raw (Join-Path $srv 'requests'))
    Contains 'lookup carries the API key' 'key=test-key' (Get-Content -Raw (Join-Path $srv 'requests'))

    Write-Host 'binary present: stdin, stdout and the plugin root go through untouched'
    $r = Invoke-Handoff @('claude', 'PreToolUse') '{"tool_name":"Bash","s":"hello"}'
    $root = $plugin.Replace('\', '/')
    Check 'native answer relayed' "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{`"tool_name`":`"Bash`",`"s`":`"hello`"}}" $r.Out
    Check 'exit 0' 0 $r.Code
    $r = Invoke-Handoff @('kiro', 'PreToolUse') '{}'
    Check 'exit code relayed' 2 $r.Code
    Check 'stderr relayed' 'err' $r.Err
    Check 'managed never hands off' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ ROGUE_HOOK_SOURCE = 'managed' }).Out
    Check 'ROGUE_NATIVE_BRIDGE=0 keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ ROGUE_NATIVE_BRIDGE = '0' }).Out
    Check 'the family switch from the env file keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{} "@{ ROGUE_NATIVE_BRIDGE_CLAUDE = '0' }").Out
    Check 'a relative root never hands off' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{} '@{}' 'plugin').Out

    Write-Host 'an installed binary gets the event with no pin'
    Remove-Item -LiteralPath (Join-Path $plugin 'rogue-hook.json')
    Check 'no pin, binary present' "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{}}" (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
    Set-Pin '0.1.0' (Get-Sha (Join-Path $srv 'blob'))

    Write-Host 'a child that outlives the budget: only the fail-open answer is written'
    $r = Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ STUB_SLEEP = '5' } -BudgetMs 1500
    Check 'fail-open answer alone' '{}' $r.Out
    Check 'exit 0' 0 $r.Code

    Write-Host 'a crash: an exit code rogue-hook never answers with gets the fail-open answer and 0'
    $r = Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ STUB_EXIT = '3' }
    Check 'fail-open answer, not the crashed one' '{}' $r.Out
    Check 'exit 0 after a crash' 0 $r.Code
    $r = Invoke-Handoff @('kiro', 'PreToolUse') '{}' @{ STUB_EXIT = '3' }
    Check 'a Kiro deny still exits 2' 2 $r.Code

    # Here, next to the stub binary, rather than in test_auto_update_ps1.ps1: the hand-off it guards
    # against runs only a binary installed the way this file installs it.
    Write-Host 'auto-update.ps1 still checks for a new plugin version with rogue-hook installed'
    # rogue-hook has no command for it: a hand-off answered {} and exited 0, so no update ever ran.
    Contains 'the binary is in place' '"native"' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
    $updater = Get-Content -Raw -LiteralPath (Join-Path $plugin 'scripts/auto-update.ps1')
    # Elsewhere it stands down at once; the rest of it runs the same on any OS.
    if (-not $onWindows) { $updater = $updater.Replace('if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { exit 0 }', '') }
    $updaterFile = Join-Path $work 'auto-update.ps1'
    [IO.File]::WriteAllText($updaterFile, $updater)
    $fetched = Join-Path $work 'fetched'
    Remove-Item -LiteralPath (Join-Path (Join-Path $sbHome '.rogue') '.auto-update-check') -ErrorAction SilentlyContinue
    # Invoke-WebRequest stands in for the network: it records each URL and serves a newer plugin.
    $prelude = @'
function Invoke-WebRequest {
    [CmdletBinding()] param([string]$Uri, [switch]$UseBasicParsing, [hashtable]$Headers, [int]$TimeoutSec)
    Add-Content -LiteralPath $env:ROGUE_TEST_FETCHED -Value $Uri
    if ($Uri -like '*versions.json') { return [pscustomobject]@{ Content = '{"schema":1,"plugins":{"claude":"99.0.0"}}' } }
    [pscustomobject]@{ Content = 'exit 0' }
}
& ([scriptblock]::Create((Get-Content -Raw -LiteralPath $env:ROGUE_TEST_UPDATER)))
'@
    Invoke-Fresh -Code $prelude -Env @{ CLAUDE_CODE_ENTRYPOINT = 'cli'; CLAUDE_PLUGIN_ROOT = $plugin; ROGUE_TEST_FETCHED = $fetched; ROGUE_TEST_UPDATER = $updaterFile } | Out-Null
    $urls = if (Test-Path -LiteralPath $fetched) { Get-Content -Raw -LiteralPath $fetched } else { '' }
    Contains 'it fetches versions.json' 'versions.json' $urls
    Contains 'and runs the installer for the newer version' 'install.ps1' $urls

    Write-Host 'ROGUE_NATIVE_BRIDGE_DIR from the env file in use'
    $empty = Join-Path $work 'empty'
    New-Item -ItemType Directory -Force -Path $empty | Out-Null
    $r = Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ HOME = $empty; USERPROFILE = $empty } "@{ ROGUE_NATIVE_BRIDGE_DIR = '$($binDir.Replace("'", "''"))' }"
    Check 'the hand-off finds the binary there' "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{}}" $r.Out
    $altHome = Join-Path $work 'alt-home'
    $altDir = Join-Path $work 'alt-bin'
    New-Item -ItemType Directory -Force -Path $altHome | Out-Null
    # Quoted as the installers write it: unquoted, the shell (and the hooks' decoder) would read a
    # Windows path's backslashes as escapes.
    $altDirQuoted = "'" + $altDir.Replace("'", "'\''") + "'"
    [IO.File]::WriteAllText((Join-Path $altHome '.rogue-env'), "export ROGUE_API_KEY=test-key`nexport ROGUE_BASE_URL=http://127.0.0.1:$port`nexport ROGUE_NATIVE_BRIDGE_DIR=$altDirQuoted`n")
    if (-not $onWindows) { & chmod 600 (Join-Path $altHome '.rogue-env') }
    Invoke-Install @{ HOME = $altHome; USERPROFILE = $altHome }
    Check 'the installer installs there' $true (Get-Installed $altDir)

    Write-Host 'a binary another user could replace never runs'
    $bin = Join-Path $binDir $exe
    Set-Exposed $bin $true
    Check 'exposed binary keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
    Set-Exposed $bin $false
    if (-not $onWindows) {
        Set-Exposed (Split-Path -Parent $bin) $true
        Check 'exposed directory keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
        Set-Exposed (Split-Path -Parent $bin) $false
    }
    Check 'a protected binary runs again' "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{}}" (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out

    Write-Host 'inside the retry interval no installer is started'
    $probeRoot = Join-Path $work 'probe-plugin'
    New-Item -ItemType Directory -Force -Path (Join-Path $probeRoot 'scripts') | Out-Null
    Copy-Item -LiteralPath (Join-Path $plugin 'scripts/native-bridge.ps1'), (Join-Path $plugin 'scripts/env-file.ps1') -Destination (Join-Path $probeRoot 'scripts')
    [IO.File]::WriteAllText((Join-Path $probeRoot 'rogue-hook.json'), "{`n  `"version`": `"0.9.0`"`n}`n")
    $started = Join-Path $work 'installer-started'
    [IO.File]::WriteAllText((Join-Path $probeRoot 'scripts/native-bridge-install.ps1'), "[IO.File]::WriteAllText('$($started.Replace("'", "''"))', 'yes')")
    Move-Item -LiteralPath $bin -Destination (Join-Path $work 'saved-bin')
    [IO.File]::WriteAllText((Join-Path (Join-Path $sbHome '.rogue') '.native-bridge-attempt'), '0')
    Check 'kept' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ ROGUE_NATIVE_BRIDGE_RETRY = '900' } -Root $probeRoot).Out
    Start-Sleep -Seconds 3
    Check 'no installer started' $false (Test-Path -LiteralPath $started)
    Check 'kept' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ ROGUE_NATIVE_BRIDGE_RETRY = '0' } -Root $probeRoot).Out
    foreach ($i in 1..100) { if (Test-Path -LiteralPath $started) { break }; Start-Sleep -Milliseconds 100 }
    Check 'with no retry interval it is' $true (Test-Path -LiteralPath $started)
    Move-Item -LiteralPath (Join-Path $work 'saved-bin') -Destination $bin

    if (-not $onWindows) {
        # On Windows the exe alone is held to the ACL rule; off Windows every directory above it too.
        Write-Host 'an install root with a directory above it another user could replace: no exec, no installer'
        $above = Join-Path $sbHome '.rogue'
        Set-Exposed $above $true
        Check 'group-writable ancestor keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
        Move-Item -LiteralPath $bin -Destination (Join-Path $work 'saved-bin')
        [IO.File]::WriteAllText((Join-Path $srv 'requests'), '')
        Check 'a missing binary there keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
        Start-Sleep -Seconds 3
        Check 'no installer was started' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))
        Invoke-Install
        Check 'the installer refuses it too' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))
        Contains 'and logs why' "rogue-hook 0.1.0: $binDir is not protected from other users" (Get-Log)
        Check 'nothing written for it' $false (Get-Installed)
        Set-Exposed $above $false
        Move-Item -LiteralPath (Join-Path $work 'saved-bin') -Destination $bin

        Write-Host "an install root reached through a symlink: only root's own link is followed"
        $link = Join-Path $work 'link'
        New-Item -ItemType SymbolicLink -Path $link -Target $binDir | Out-Null
        $viaLink = "@{ ROGUE_NATIVE_BRIDGE_DIR = '$($link.Replace("'", "''"))' }"
        Check 'our own symlink keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{} $viaLink).Out
        $emptyBin = Join-Path $work 'empty-bin'
        New-Item -ItemType Directory -Force -Path $emptyBin | Out-Null
        $emptyLink = Join-Path $work 'empty-link'
        New-Item -ItemType SymbolicLink -Path $emptyLink -Target $emptyBin | Out-Null
        [IO.File]::WriteAllText((Join-Path $srv 'requests'), '')
        Check 'a missing binary under it keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{} "@{ ROGUE_NATIVE_BRIDGE_DIR = '$($emptyLink.Replace("'", "''"))' }").Out
        Start-Sleep -Seconds 3
        Check 'and starts no installer' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))
        Check 'nothing written under it' 0 @(Get-ChildItem -Force -LiteralPath $emptyBin).Count
        # Only root can chown a link, so a stat wrapper reports root as its owner when asked without -L.
        # (On macOS every case here also runs through /var, a link root owns.)
        $wrapDir = Join-Path $work 'root-stat'
        New-Item -ItemType Directory -Force -Path $wrapDir | Out-Null
        $wrap = "#!/bin/sh`nreal=`$(PATH=/usr/bin:/bin command -v stat)`n" +
            "case `"`$1:`$2`" in -c:%u|-f:%u) ;; *) exec `"`$real`" `"`$@`" ;; esac`n" +
            "flag=`$1; shift 2`nfor p; do`n" +
            "  if [ `"`$p`" = '$link' ]; then echo 0; else `"`$real`" `"`$flag`" '%u' `"`$p`" || exit 1; fi`ndone`n"
        [IO.File]::WriteAllText((Join-Path $wrapDir 'stat'), $wrap)
        & chmod 755 (Join-Path $wrapDir 'stat')
        $r = Invoke-Handoff @('claude', 'PreToolUse') '{}' @{ PATH = "$wrapDir$([IO.Path]::PathSeparator)$env:PATH" } $viaLink
        Check 'a root-owned symlink is followed' "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{}}" $r.Out
        Remove-Item -LiteralPath $link -Force
    } else {
        Write-Host 'Windows: the install directory itself'
        Set-Exposed $binDir $true
        Check 'a directory another user can write keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
        Set-Exposed $binDir $false
        $junction = Join-Path $work 'jbin'
        New-Item -ItemType Junction -Path $junction -Target $binDir | Out-Null
        Check 'a junction in the chain keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{} "@{ ROGUE_NATIVE_BRIDGE_DIR = '$($junction.Replace("'", "''"))' }").Out
        # Removes the junction alone, never what it points at.
        [IO.Directory]::Delete($junction)
        Write-Host 'Windows: the directories above the install root'
        $parent = Split-Path -Parent $binDir
        $everyone = New-Object System.Security.Principal.SecurityIdentifier 'S-1-1-0'
        foreach ($case in @(@('DeleteSubdirectoriesAndFiles', 'kept', 'a parent another user can delete children of keeps the script'),
                            @('CreateDirectories', "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{}}", 'a parent another user can only create in still hands off'))) {
            $acl = Get-Acl -LiteralPath $parent
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule ($everyone, $case[0], 'Allow')
            $acl.AddAccessRule($rule); Set-Acl -LiteralPath $parent -AclObject $acl
            Check $case[2] $case[1] (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
            $acl = Get-Acl -LiteralPath $parent; [void]$acl.RemoveAccessRule($rule); Set-Acl -LiteralPath $parent -AclObject $acl
        }
        # An owner may rewrite the ACL without any allow entry; icacls enables the restore privilege that
        # setting another owner needs.
        & icacls $parent /setowner '*S-1-5-32-545' | Out-Null
        Check 'a parent owned by another identity keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
        & icacls $parent /setowner "*$([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)" | Out-Null
        $above = Join-Path $work 'jparent'
        New-Item -ItemType Junction -Path $above -Target $parent | Out-Null
        $viaAbove = Join-Path $above (Split-Path -Leaf $binDir)
        Check 'a junction above the install root keeps the script' 'kept' (Invoke-Handoff @('claude', 'PreToolUse') '{}' @{} "@{ ROGUE_NATIVE_BRIDGE_DIR = '$($viaAbove.Replace("'", "''"))' }").Out
        [IO.Directory]::Delete($above)
        Check 'the default path still hands off' "{`"native`":`"claude PreToolUse root=$root`",`"stdin`":{}}" (Invoke-Handoff @('claude', 'PreToolUse') '{}').Out
    }

    Write-Host 'already installed: no download, and a binary that updated itself is never replaced'
    [IO.File]::WriteAllText((Join-Path $srv 'requests'), '')
    [IO.File]::WriteAllText($bin, 'newer')
    Invoke-Install
    Check 'no request' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))
    Check 'the newer binary stays' 'newer' ([IO.File]::ReadAllText($bin))
    Remove-Item -LiteralPath $bin -Force

    # Off Windows the sh installer runs, and test_native_bridge_sh.sh holds its lock.
    if ($onWindows) {
        Write-Host 'an update lock held by the binary: the installer leaves the work to it'
        $held = [IO.File]::Open((Join-Path (Join-Path $sbHome '.rogue') '.self-update.lock'), 'OpenOrCreate', 'ReadWrite', 'ReadWrite')
        $held.Lock(0, 1)
        Invoke-Install
        Check 'no request while it is held' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))
        Check 'nothing installed' $false (Get-Installed)
        $held.Dispose()
        Invoke-Install
        Check 'installed once it is free' $true (Get-Installed)
        Remove-Item -LiteralPath $bin -Force
    }

    Write-Host 'a download that does not match the pin is never installed'
    New-Stub '0.2.0'
    Set-Pin '0.2.0' ('0' * 64)
    Invoke-Install
    Check 'no binary' $false (Get-Installed)
    Contains 'log reports mismatch' 'sha256 mismatch' (Get-Log)

    if ($onWindows) {
        Write-Host 'a download that matches the pin without our signature never runs'
        foreach ($case in @(@('0.2.1', '', $false), @('0.2.2', 'Someone Else', $false), @('0.2.3', 'Qualifire inc.', $true))) {
            $ran = Join-Path $work "ran-$($case[0])"
            New-Stub $case[0] $case[1]
            Set-Pin $case[0] (Get-Sha (Join-Path $srv 'blob'))
            Invoke-Install @{ STUB_RAN = $ran }
            Check "signer '$($case[1])': ran" $case[2] (Test-Path -LiteralPath $ran)
            Check "signer '$($case[1])': installed" $case[2] (Get-Installed)
            if (-not $case[2]) { Contains 'log reports it' "$($case[0]): downloaded binary is not signed by Rogue" (Get-Log) }
        }
        Remove-Item -LiteralPath $bin -Force
        New-Stub '0.2.0'
    }

    Write-Host 'a binary that reports another version is not installed'
    Set-Pin '0.3.0' (Get-Sha (Join-Path $srv 'blob'))
    Invoke-Install
    Check 'no binary' $false (Get-Installed)
    Contains 'log reports it' 'does not run here' (Get-Log)

    Write-Host 'a failed attempt is not retried inside the retry interval'
    Invoke-Install @{ ROGUE_NATIVE_BRIDGE_RETRY = '900' }
    Check 'no request' '' ([IO.File]::ReadAllText((Join-Path $srv 'requests')))

    Write-Host 'a binary that never answers --version is killed and not installed'
    New-Stub '0.5.0'
    Set-Pin '0.5.0' (Get-Sha (Join-Path $srv 'blob'))
    Invoke-Install @{ STUB_HANG = '1' }
    Check 'no binary' $false (Get-Installed)
    Contains 'log reports it' '0.5.0: downloaded binary does not run here' (Get-Log)
    Check 'no temp file left' 0 (Get-Staged)

    Write-Host "the route's two 404s: an organization it does not serve, and a release it does not have"
    New-Stub '0.6.0'
    Set-Pin '0.6.0' (Get-Sha (Join-Path $srv 'blob'))
    $outcome = Join-Path $work 'outcome'
    foreach ($case in @(@('not-served', 'not served to this organization;'), @('missing', 'release 0.6.0 not found for '))) {
        [IO.File]::WriteAllText((Join-Path $srv $case[0]), '')
        Invoke-Install @{ ROGUE_NATIVE_BRIDGE_OUTCOME = $outcome }
        Remove-Item -LiteralPath (Join-Path $srv $case[0])
        Check "no binary ($($case[0]))" $false (Get-Installed)
        Contains "this attempt's outcome ($($case[0]))" $case[1] ([IO.File]::ReadAllText($outcome))
    }

    Write-Host 'install.ps1 installs from the plugins this run installed, and says why when it cannot'
    $installPs1 = (Join-Path $repo 'install.ps1').Replace("'", "''")
    function Invoke-Bootstrap {
        param([string[]]$Roots)
        Remove-Item -LiteralPath (Join-Path $binDir $exe), (Join-Path (Join-Path $sbHome '.rogue') '.native-bridge-attempt') -ErrorAction SilentlyContinue
        [IO.File]::WriteAllText((Join-Path $srv 'requests'), '')
        $list = ($Roots | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ','
        (Invoke-Fresh -Code "`$env:ROGUE_INSTALL_LIB_ONLY = '1'; . '$installPs1'; Install-NativeBridge @($list)").Out
    }
    New-Stub '0.7.0'
    Set-Pin '0.7.0' (Get-Sha (Join-Path $srv 'blob'))
    # A plugin whose pin names no version: its installer stops before any attempt.
    $noVersion = Join-Path $work 'no-version'
    Copy-Item -Recurse -LiteralPath $plugin -Destination $noVersion
    [IO.File]::WriteAllText((Join-Path $noVersion 'rogue-hook.json'), (Get-Content -LiteralPath (Join-Path $plugin 'rogue-hook.json') | Where-Object { $_ -notmatch '"version"' }) -join "`n")
    [IO.File]::WriteAllText((Join-Path $srv 'not-served'), '')
    Check 'not served: no warning' '' (Invoke-Bootstrap @($plugin)).Trim()
    Remove-Item -LiteralPath (Join-Path $srv 'not-served')
    [IO.File]::WriteAllText((Join-Path $srv 'missing'), '')
    Contains 'missing release: warns' 'not installed (release 0.7.0 not found for ' (Invoke-Bootstrap @($plugin))
    Remove-Item -LiteralPath (Join-Path $srv 'missing')
    $out = Invoke-Bootstrap @($noVersion, $plugin)
    Check 'a plugin whose installer makes no attempt is passed over' $true (Get-Installed)
    Contains 'and says so' 'Native bridge -> ' $out

    # Under `iwr | iex` install.ps1 runs in the caller's session, so the caller's values come back,
    # also when an installer cannot even be started.
    function Invoke-CallerEnv {
        param([string]$Root, [string]$Prelude = '')
        Remove-Item -LiteralPath (Join-Path $binDir $exe), (Join-Path (Join-Path $sbHome '.rogue') '.native-bridge-attempt') -ErrorAction SilentlyContinue
        $q = $Root.Replace("'", "''")
        (Invoke-Fresh -Code ("`$env:ROGUE_INSTALL_LIB_ONLY = '1'; . '$installPs1'; $Prelude; " +
            "`$env:ROGUE_NATIVE_BRIDGE_RETRY = 'caller'; Remove-Item Env:ROGUE_NATIVE_BRIDGE_OUTCOME -ErrorAction SilentlyContinue; " +
            "Install-NativeBridge @('$q') | Out-Null; 'retry=[' + `$env:ROGUE_NATIVE_BRIDGE_RETRY + '] outcome=[' + `$env:ROGUE_NATIVE_BRIDGE_OUTCOME + ']'")).Out
    }
    Contains "an attempt restores the caller's values" 'retry=[caller] outcome=[]' (Invoke-CallerEnv $plugin)
    $mjsOnly = Join-Path $work 'mjs-only'
    Copy-Item -Recurse -LiteralPath $plugin -Destination $mjsOnly
    Remove-Item -LiteralPath (Join-Path $mjsOnly 'scripts/native-bridge-install.ps1')
    [IO.File]::WriteAllText((Join-Path $mjsOnly 'scripts/native-bridge-install.mjs'), '')
    Contains "so does an installer that fails to start" 'retry=[caller] outcome=[]' (Invoke-CallerEnv $mjsOnly "function node { throw 'cannot start' }")
} finally {
    if ($server) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }
    foreach ($cert in $script:certs.Values) {
        Set-TestTrust $cert 'Remove'
        Remove-Item -LiteralPath $cert.PSPath -ErrorAction SilentlyContinue
    }
    Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue
}
if ($script:fails -gt 0) { Write-Host "FAIL: $($script:fails) check(s)"; exit 1 }
Write-Host 'OK: native bridge hand-off and install (PowerShell)'
