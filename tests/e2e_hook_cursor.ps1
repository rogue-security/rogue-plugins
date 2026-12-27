#!/usr/bin/env pwsh
# END-TO-END test for the Cursor PowerShell hook's heartbeat and log upload, AS hooks.json LAUNCHES IT.
#
#   powershell -NoProfile -File tests/e2e_hook_cursor.ps1
#
# A bad merge sent every heartbeat twice (the second one outside the throttle) and passed an unset
# variable as the shipper version, so the API refused every Windows log upload with a 400 (ROG-894).
# Text checks on hook.ps1 passed throughout. The server below refuses an empty version as the API does.
#
# %USERPROFILE% is redirected into a sandbox, so the developer's real ~/.rogue is never read or written.

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$pluginRoot = Join-Path $repo 'plugins\cursor'
$failures = 0

function Check {
    param([string]$Label, [string]$Expected, [string]$Actual)
    if ($Expected -eq $Actual) { Write-Host "  ok: $Label" }
    else { Write-Host "FAIL: $Label (expected [$Expected], got [$Actual])"; $script:failures++ }
}

if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
    Write-Host 'SKIP: hook.ps1 stands down on non-Windows - this suite needs windows-latest.'
    exit 0
}

# Both outrank the sandbox's .rogue-env, so the events would go to a real server with a real key.
foreach ($realEnv in 'C:\ProgramData\rogue\env', (Join-Path $pluginRoot 'env')) {
    if (Test-Path -LiteralPath $realEnv) { Write-Host "FAIL: $realEnv overrides the sandbox; run this without it"; exit 1 }
}

$touched = @([Environment]::GetEnvironmentVariables().Keys | Where-Object { $_ -like 'ROGUE_*' }) +
    @('USERPROFILE', 'CURSOR_PLUGIN_ROOT', 'ROGUE_NATIVE_BRIDGE') | Select-Object -Unique
$original = @{}
foreach ($name in $touched) {
    $original[$name] = [Environment]::GetEnvironmentVariable($name)
    if ($name -like 'ROGUE_*') { [Environment]::SetEnvironmentVariable($name, $null) }
}
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('rogue-e2ecur-' + [Guid]::NewGuid().ToString('N'))
$sandboxHome = Join-Path $sandbox 'home'
New-Item -ItemType Directory -Path $sandboxHome -Force | Out-Null

$probe = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
$probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
$listener = New-Object Net.HttpListener
$listener.Prefixes.Add("http://localhost:$port/")
$requests = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
$server = [PowerShell]::Create().AddScript({
    param($listener, $requests)
    while ($listener.IsListening) {
        try { $context = $listener.GetContext() } catch { break }
        $reader = New-Object IO.StreamReader $context.Request.InputStream, ([Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        $path = $context.Request.Url.AbsolutePath
        $code = 200
        if ($path -eq '/api/v1/hooks/logs' -and -not ($body | ConvertFrom-Json).shipper_version) { $code = 400 }
        [void]$requests.Add([pscustomobject]@{ Path = $path; Body = $body; Code = $code })
        $context.Response.StatusCode = $code
        $answer = [Text.Encoding]::UTF8.GetBytes('{}')
        $context.Response.OutputStream.Write($answer, 0, $answer.Length)
        $context.Response.Close()
    }
}).AddArgument($listener).AddArgument($requests)

# The comma keeps a single match an array: PowerShell 5.1 unrolls it and its .Count is empty.
function Get-Requests { param([string]$Path) return , @($requests.ToArray() | Where-Object { $_.Path -eq $Path }) }

function Invoke-Event {
    param([string]$Event)
    $command = @($hooks.$Event | Where-Object { $_.command -like 'powershell*' })[0].command
    $payload = Join-Path $sandbox "$Event.json"
    Set-Content -LiteralPath $payload -Encoding Ascii -Value ('{"hook_event_name":"' + $Event + '","conversation_id":"e2e"}')
    $uploads = (Get-Requests '/api/v1/hooks/logs').Count
    # cmd /s strips only the outer quotes, so the command reaches cmd.exe as Cursor hands it over.
    Start-Process -FilePath 'cmd.exe' -ArgumentList ('/d /s /c "' + $command + '"') -WorkingDirectory $pluginRoot `
        -NoNewWindow -Wait -RedirectStandardInput $payload -RedirectStandardOutput (Join-Path $sandbox "$Event.out")
    # The shipper is a detached child process.
    for ($i = 0; $i -lt 150 -and (Get-Requests '/api/v1/hooks/logs').Count -eq $uploads; $i++) { Start-Sleep -Milliseconds 100 }
}

try {
    $listener.Start()
    [void]$server.BeginInvoke()
    # The shipper's own throttle is off so that both turns upload; the heartbeat keeps its default interval.
    Set-Content -LiteralPath (Join-Path $sandboxHome '.rogue-env') -Encoding Ascii -Value @(
        "export ROGUE_API_KEY='e2e-key'", "export ROGUE_ACTOR_EMAIL='e2e@rogue.security'",
        "export ROGUE_ACTOR_NAME='E2E'", "export ROGUE_BASE_URL='http://localhost:$port'",
        "export ROGUE_SHIP_MIN_INTERVAL='0'")
    $env:USERPROFILE = $sandboxHome
    $env:CURSOR_PLUGIN_ROOT = $pluginRoot
    $env:ROGUE_NATIVE_BRIDGE = '0'
    $version = (Get-Content -Raw (Join-Path $pluginRoot '.cursor-plugin\plugin.json') | ConvertFrom-Json).version
    $hooks = (Get-Content -Raw (Join-Path $pluginRoot 'hooks\hooks.json') | ConvertFrom-Json).hooks

    Invoke-Event 'sessionStart'
    Invoke-Event 'stop'

    $heartbeats = Get-Requests '/api/v1/hooks/status'
    Check 'a session start and a turn inside one interval send one heartbeat' '1' $heartbeats.Count
    Check 'the heartbeat carries the plugin version' $version (@($heartbeats | ForEach-Object { ($_.Body | ConvertFrom-Json).version }) -join ',')
    $uploads = Get-Requests '/api/v1/hooks/logs'
    Check 'both events upload the hook log' '2' $uploads.Count
    Check 'every upload carries the plugin version' "$version,$version" (@($uploads | ForEach-Object { ($_.Body | ConvertFrom-Json).shipper_version }) -join ',')
    Check 'the server accepts every upload' '200,200' (@($uploads | ForEach-Object { $_.Code }) -join ',')
    $log = Get-Content -LiteralPath (Join-Path $sandboxHome '.rogue\logs\cursor.log')
    $lines = @($log | ForEach-Object { if ($_ -match 'heartbeat=.*$') { $Matches[0].Trim() } }) -join '; '
    Check 'the hook log names the version on both heartbeat lines' "heartbeat=200 ver=$version; heartbeat=throttled ver=$version" $lines
} catch {
    Write-Host "FAIL: aborted: $($_.Exception.Message)"
    $failures++
} finally {
    $listener.Close()
    $server.Dispose()
    foreach ($name in $touched) { [Environment]::SetEnvironmentVariable($name, $original[$name]) }
    if ($failures -eq 0) { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    else { Write-Host "sandbox kept for diagnosis: $sandbox" }
}

Write-Host ''
if ($failures -eq 0) { Write-Host 'All end-to-end Cursor hook tests passed.'; exit 0 }
Write-Host "$failures failure(s)."
exit 1
