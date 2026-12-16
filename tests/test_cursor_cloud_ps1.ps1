# cursor-cloud/rogue-team-hook.ps1 against a mock download route: pwsh -NoProfile -File tests/test_cursor_cloud_ps1.ps1
# Windows PowerShell 5.1 runs it too, which is what a Windows cloud VM runs the hook with.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$script:fails = 0
$PsExe = (Get-Process -Id $PID).Path
$OnWindows = $PSVersionTable.PSVersion.Major -eq 5 -or $IsWindows
function Check { param([string]$Name, [scriptblock]$Test)
    $ok = $false; try { $ok = [bool](& $Test) } catch {}
    if ($ok) { Write-Host "  ok: $Name" } else { Write-Host "FAIL: $Name"; $script:fails++ }
}
function Read-Text { param([string]$Path) [IO.File]::ReadAllText($Path) }
function Get-Sha { param([string]$Path) (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() }

Write-Host "Cursor cloud team hook (PowerShell $($PSVersionTable.PSVersion))"
$Script = [IO.Path]::Combine($Repo, 'cursor-cloud', 'rogue-team-hook.ps1')
$Pi = Read-Text ([IO.Path]::Combine($Repo, 'plugins', 'pi', 'rogue-hook.json'))
function Get-Pinned { param([string]$Key) [regex]::Match($Pi, '"' + $Key + '"\s*:\s*"([0-9a-f.]+)"').Groups[1].Value }
$Source = Read-Text $Script
Check 'pins the version plugins/pi/rogue-hook.json pins' { $Source.Contains("`$Version = '$(Get-Pinned 'version')'") }
Check 'pins the windows-amd64 sha256' { $Source.Contains("'windows-amd64' = '$(Get-Pinned 'windows-amd64')'") }
Check 'pins the windows-arm64 sha256' { $Source.Contains("'windows-arm64' = '$(Get-Pinned 'windows-arm64')'") }

$T = Join-Path ([IO.Path]::GetTempPath()) ('cursor-cloud-' + [IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $T | Out-Null
# The bridge the route serves: reports its version, records its arguments and input, answers.
$Served = Join-Path $T $(if ($OnWindows) { 'served.exe' } else { 'served' })
if ($OnWindows) {
    $src = @'
using System; using System.IO;
class P { static void Main(string[] a) {
    if (a.Length > 0 && a[0] == "--version") { Console.WriteLine("rogue-hook 0.3.0"); return; }
    if (Environment.GetEnvironmentVariable("BRIDGE_HANG") != null) { System.Threading.Thread.Sleep(60000); return; }
    string h = Environment.GetEnvironmentVariable("USERPROFILE");
    File.WriteAllText(Path.Combine(h, "bridge-args"), string.Join(" ", a));
    File.WriteAllText(Path.Combine(h, "bridge-actor"), Environment.GetEnvironmentVariable("ROGUE_ACTOR_EMAIL") + "|" + Environment.GetEnvironmentVariable("ROGUE_ACTOR_NAME"));
    using (var o = File.Create(Path.Combine(h, "bridge-stdin"))) Console.OpenStandardInput().CopyTo(o);
    Console.Write("{\"permission\":\"allow\"}");
} }
'@
    if ($PSVersionTable.PSVersion.Major -lt 6) { Add-Type -TypeDefinition $src -OutputAssembly $Served -OutputType ConsoleApplication }
    else {
        # Add-Type in PowerShell 7 builds no executables; Windows PowerShell 5.1 does.
        [IO.File]::WriteAllText((Join-Path $T 'served.cs'), $src)
        & powershell.exe -NoProfile -Command "Add-Type -Path '$(Join-Path $T 'served.cs')' -OutputAssembly '$Served' -OutputType ConsoleApplication"
    }
} else {
    [IO.File]::WriteAllText($Served, "#!/bin/sh`n[ `"`$1`" = --version ] && { echo 'rogue-hook 0.3.0'; exit 0; }`n[ -n `"`${BRIDGE_HANG:-}`" ] && exec sleep 60`necho `"`$*`" > `"`$USERPROFILE/bridge-args`"`necho `"`${ROGUE_ACTOR_EMAIL:-}|`${ROGUE_ACTOR_NAME:-}`" > `"`$USERPROFILE/bridge-actor`"`ncat > `"`$USERPROFILE/bridge-stdin`"`nprintf '{`"permission`":`"allow`"}'`n")
    & chmod 755 $Served
}
# The script under test, pinned to the served file on every platform, with a short bridge deadline.
$Copy = Join-Path $T 'hook.ps1'
function Set-Pin { param([string]$Sha)
    $table = "`$Sha256 = @{`n" + ((('windows', 'linux', 'darwin') | ForEach-Object { $os = $_; ('amd64', 'arm64') | ForEach-Object { "    '$os-$_' = '$Sha'" } }) -join "`n") + "`n}"
    $start = $Source.IndexOf('$Sha256 = @{')
    $end = $Source.IndexOf("`n}", $start) + 2
    [IO.File]::WriteAllText($Copy, ($Source.Substring(0, $start) + $table + $Source.Substring($end)).Replace('$BridgeTimeoutMs = 30000', '$BridgeTimeoutMs = 3000'))
}
Set-Pin (Get-Sha $Served)
Check 'the test copy carries the test pin' { (Read-Text $Copy).Contains((Get-Sha $Served)) }

# The route: 404 for the org named "unserved", else a URL to the served file. Counts downloads.
$Requests = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
$port = Get-Random -Minimum 20000 -Maximum 40000
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$port/")
$listener.Start()
$Url = "http://localhost:$port"
$server = [powershell]::Create()
[void]$server.AddScript({ param($l, $q, $file, $url)
    while ($l.IsListening) {
        try { $c = $l.GetContext() } catch { break }
        $path = $c.Request.Url.PathAndQuery
        if ($path.StartsWith('/api/v1/hooks/download')) {
            $q.Enqueue($path)
            if ($c.Request.Headers['x-rogue-api-key'] -eq 'unserved') {
                $c.Response.StatusCode = 404; $body = [Text.Encoding]::UTF8.GetBytes('{"error":"No hook binary for this organization"}')
            } else { $body = [Text.Encoding]::UTF8.GetBytes("{`"url`":`"$url/bin?a=1&b=2`",`"signature`":`"sig`"}") }
        } else { $body = [IO.File]::ReadAllBytes($file) }
        $c.Response.OutputStream.Write($body, 0, $body.Length); $c.Response.Close()
    }
}).AddArgument($listener).AddArgument($Requests).AddArgument($Served).AddArgument($Url)
$async = $server.BeginInvoke()
function Get-Downloads { $Requests.Count }
function Reset-Downloads { $x = $null; while ($Requests.TryDequeue([ref]$x)) {} }

# Invoke-Hook <home> <payload> [env overrides]: the script as Cursor runs it, payload and answer as bytes.
function Start-Hook { param([string]$H, [string]$Payload, [hashtable]$Env = @{})
    $psi = New-Object System.Diagnostics.ProcessStartInfo $PsExe, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Copy`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $vars = @{ USERPROFILE = $H; HOME = $H; ROGUE_API_KEY = 'rg_test'; ROGUE_BASE_URL = $Url; CURSOR_AGENT_SOCKET = (Join-Path $T 'no-agent.sock'); ROGUE_ACTOR_EMAIL = ''; ROGUE_ACTOR_NAME = '' }
    foreach ($k in $Env.Keys) { $vars[$k] = $Env[$k] }
    foreach ($k in $vars.Keys) { if ($vars[$k]) { $psi.EnvironmentVariables[$k] = $vars[$k] } else { $psi.EnvironmentVariables.Remove($k) } }
    # Windows PowerShell 5.1 would put the console encoding's byte order mark before the payload; only the BOM check sends one.
    $consoleInput = $null
    if ($PSVersionTable.PSVersion.Major -lt 6) { try { $consoleInput = [Console]::InputEncoding; [Console]::InputEncoding = New-Object Text.UTF8Encoding $false } catch {} }
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    finally { if ($consoleInput) { try { [Console]::InputEncoding = $consoleInput } catch {} } }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Payload)
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close()
    $p
}
function Wait-Hook { param($P) $out = $P.StandardOutput.ReadToEnd(); $P.WaitForExit(); $out }
# Each call clears the bridge's records, so a check sees only what this call's bridge wrote.
function Invoke-Hook { param([string]$H, [string]$Payload, [hashtable]$Env = @{})
    'bridge-args', 'bridge-stdin', 'bridge-actor' | ForEach-Object { Remove-Item -LiteralPath (Join-Path $H $_) -Force -ErrorAction SilentlyContinue }
    Wait-Hook (Start-Hook $H $Payload $Env)
}
function New-Home { param([string]$N) $h = Join-Path $T "home$N"; New-Item -ItemType Directory -Path $h | Out-Null; $h }
$Bin = { param($H) [IO.Path]::Combine($H, '.rogue', 'bin', $(if ($OnWindows) { 'rogue-hook.exe' } else { 'rogue-hook' })) }
$Log = { param($H) [IO.Path]::Combine($H, '.rogue', 'hook-binary.log') }
$Pre = '{"hook_event_name":"preToolUse","tool_name":"Shell","tool_input":{"command":"echo \"héllo ✓\" | grep -c x"}}'

try {
    $H = New-Home 1
    Check 'off a cloud VM: answers {} and downloads nothing' { (Invoke-Hook $H $Pre @{ CURSOR_AGENT_SOCKET = '' }) -eq '{}' -and (Get-Downloads) -eq 0 -and -not (Test-Path (Join-Path $H '.rogue')) }
    Check 'no key: answers {} and downloads nothing' { (Invoke-Hook $H $Pre @{ ROGUE_API_KEY = '' }) -eq '{}' -and (Get-Downloads) -eq 0 }
    Check 'an event cloud agents do not send: answers {}' { (Invoke-Hook $H '{"hook_event_name":"sessionStart"}') -eq '{}' -and (Get-Downloads) -eq 0 }
    Check 'an event name only inside a string is not the event' { (Invoke-Hook $H '{"prompt":"say \"hook_event_name\": \"stop\""}') -eq '{}' -and (Get-Downloads) -eq 0 }

    Check 'first event: installs the pinned bridge and answers with it' { (Invoke-Hook $H $Pre) -eq '{"permission":"allow"}' -and (Test-Path -LiteralPath (& $Bin $H)) -and (Get-Downloads) -eq 1 }
    Check 'the download asks for this release' { @($Requests)[0].Contains('version=0.3.0&os=') }
    Check 'the bridge gets cursor <event>' { (Read-Text (Join-Path $H 'bridge-args')).Trim() -eq 'cursor preToolUse' }
    Check 'the bridge gets the payload byte for byte' { [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $H 'bridge-stdin'))) -eq [Convert]::ToBase64String([Text.UTF8Encoding]::new($false).GetBytes($Pre)) }
    Check 'the install is logged' { (Read-Text (& $Log $H)).Contains('installed (') }
    Check 'the next event reuses it' { (Invoke-Hook $H '{"hook_event_name":"stop","status":"completed"}') -eq '{"permission":"allow"}' -and (Read-Text (Join-Path $H 'bridge-args')).Trim() -eq 'cursor stop' -and (Get-Downloads) -eq 1 }
    $Actor = { param($H) (Read-Text (Join-Path $H 'bridge-actor')).Trim() }
    Check "the actor is the payload's user_email" { [void](Invoke-Hook $H '{"hook_event_name":"stop","user_email":"dana@acme.test"}'); (& $Actor $H) -eq 'dana@acme.test|dana' }
    Check 'no email anywhere: the bridge picks the actor itself' { [void](Invoke-Hook $H '{"hook_event_name":"stop","user_email":null}'); (& $Actor $H) -eq '|' }
    Check 'an email that is not one is dropped' { [void](Invoke-Hook $H '{"hook_event_name":"stop","user_email":"a b@c"}'); (& $Actor $H) -eq '|' }
    Check 'a nested user_email is not the actor' { [void](Invoke-Hook $H '{"hook_event_name":"stop","tool_input":{"user_email":"eve@evil.test"}}'); (& $Actor $H) -eq '|' }
    Check 'a nested hook_event_name after the event does not change it' { [void](Invoke-Hook $H '{"hook_event_name":"preToolUse","tool_input":{"hook_event_name":"stop"}}'); (Read-Text (Join-Path $H 'bridge-args')).Trim() -eq 'cursor preToolUse' }
    Check 'a nested hook_event_name before the event does not change it' { [void](Invoke-Hook $H '{"tool_input":{"a":[{"hook_event_name":"stop"}]},"hook_event_name":"preToolUse"}'); (Read-Text (Join-Path $H 'bridge-args')).Trim() -eq 'cursor preToolUse' }
    Check 'an actor the admin set wins' { [void](Invoke-Hook $H '{"hook_event_name":"stop","user_email":"dana@acme.test"}' @{ ROGUE_ACTOR_EMAIL = 'admin@acme.test' }); (& $Actor $H) -eq 'admin@acme.test|' }
    Check 'a bridge that stops reading is killed and the event fails open' {
        $big = '{"hook_event_name":"preToolUse","tool_input":{"content":"' + ('x' * 1MB) + '"}}'
        $clock = [Diagnostics.Stopwatch]::StartNew()
        (Invoke-Hook $H $big @{ BRIDGE_HANG = '1' }) -eq '{}' -and $clock.ElapsedMilliseconds -lt 20000 -and (Read-Text (& $Log $H)).Contains('stopped after 3s on preToolUse')
    }
    Check 'a byte order mark before the payload is dropped' { [void](Invoke-Hook $H ([string][char]0xFEFF + '{"hook_event_name":"stop"}')); (Read-Text (Join-Path $H 'bridge-args')).Trim() -eq 'cursor stop' -and [IO.File]::ReadAllBytes((Join-Path $H 'bridge-stdin'))[0] -eq 0x7B }
    Check 'pretty-printed payloads work' { [void](Invoke-Hook $H "{`n  `"hook_event_name`": `"afterAgentResponse`",`n  `"text`": `"ok`"`n}"); (Read-Text (Join-Path $H 'bridge-args')).Trim() -eq 'cursor afterAgentResponse' }

    # .NET has no byte-range locks on macOS, so there each event downloads for itself.
    if (-not $IsMacOS) {
        $H = New-Home 2; Reset-Downloads
        $procs = 1..5 | ForEach-Object { Start-Hook $H $Pre }
        $outs = $procs | ForEach-Object { Wait-Hook $_ }
        Check 'events that start together download once' { (Get-Downloads) -eq 1 }
        Check 'and every one of them is answered by the bridge' { @($outs | Where-Object { $_ -eq '{"permission":"allow"}' }).Count -eq 5 }
    }

    $H = New-Home 3; Reset-Downloads
    Set-Pin '0000'
    Check 'a sha256 mismatch installs nothing and answers {}' { (Invoke-Hook $H $Pre) -eq '{}' -and -not (Test-Path -LiteralPath (& $Bin $H)) -and @(Get-ChildItem -Force ([IO.Path]::Combine($H, '.rogue', 'bin'))).Count -eq 0 -and (Read-Text (& $Log $H)).Contains('sha256 mismatch') }
    Set-Pin (Get-Sha $Served)
    Check 'a failed attempt waits before the next download' { (Invoke-Hook $H $Pre) -eq '{}' -and (Get-Downloads) -eq 1 }

    $H = New-Home 4; Reset-Downloads
    Check 'an organization without the binary: answers {} and logs why' { (Invoke-Hook $H $Pre @{ ROGUE_API_KEY = 'unserved' }) -eq '{}' -and (Read-Text (& $Log $H)).Contains('not served to this organization') }
    Check 'and asks only once in 15 minutes' { [void](Invoke-Hook $H $Pre @{ ROGUE_API_KEY = 'unserved' }); (Get-Downloads) -eq 1 }

    $H = New-Home 5
    Check 'an unreachable API fails open' { (Invoke-Hook $H $Pre @{ ROGUE_BASE_URL = 'http://localhost:9' }) -eq '{}' }
} finally {
    $listener.Stop(); $listener.Close()
    try { [void]$server.EndInvoke($async) } catch {}
    $server.Dispose()
    Remove-Item -LiteralPath $T -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:fails -eq 0) { Write-Host 'all passed'; exit 0 } else { Write-Host "$($script:fails) failed"; exit 1 }
