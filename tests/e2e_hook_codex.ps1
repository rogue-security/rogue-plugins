#!/usr/bin/env pwsh
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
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

foreach ($realEnv in 'C:\ProgramData\rogue\env', (Join-Path $repo 'plugins\codex\env')) {
    if (Test-Path -LiteralPath $realEnv) { Write-Host "FAIL: $realEnv overrides the sandbox; run this without it"; exit 1 }
}

$touched = @([Environment]::GetEnvironmentVariables().Keys | Where-Object { $_ -like 'ROGUE_*' }) +
    @('USERPROFILE', 'PLUGIN_ROOT', 'ROGUE_NATIVE_BRIDGE') | Select-Object -Unique
$original = @{}
foreach ($name in $touched) {
    $original[$name] = [Environment]::GetEnvironmentVariable($name)
    if ($name -like 'ROGUE_*') { [Environment]::SetEnvironmentVariable($name, $null) }
}
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('rogue e2e codex ' + [Guid]::NewGuid().ToString('N'))
$pluginRoot = Join-Path $sandbox 'codex'
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
Copy-Item -Recurse -LiteralPath (Join-Path $repo 'plugins\codex') -Destination $pluginRoot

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
        [void]$requests.Add([pscustomobject]@{ Path = $context.Request.Url.AbsolutePath; Body = $reader.ReadToEnd() })
        $answer = [Text.Encoding]::UTF8.GetBytes('{}')
        $context.Response.OutputStream.Write($answer, 0, $answer.Length)
        $context.Response.Close()
    }
}).AddArgument($listener).AddArgument($requests)

function Get-RequestCount {
    param([string]$Path, [string]$BodyPattern = '*')
    return @($requests.ToArray() | Where-Object { $_.Path -eq $Path -and $_.Body -like $BodyPattern }).Count
}

function Start-AsCodex {
    param([string]$Shell, [string]$Command, [string]$StandardInput)
    $command = $Command.Replace('${PLUGIN_ROOT}', $pluginRoot)
    $start = New-Object Diagnostics.ProcessStartInfo
    if ($Shell -eq 'cmd') {
        $start.FileName = 'cmd.exe'
        $start.Arguments = '/C "' + $command + '"'
    } else {
        $start.FileName = 'powershell.exe'
        $start.Arguments = '-NoProfile -Command "' + $command.Replace('"', '\"') + '"'
    }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($start)
    $process.StandardInput.Write($StandardInput)
    $process.StandardInput.Close()
    $output = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output }
}

try {
    $listener.Start()
    [void]$server.BeginInvoke()
    $env:PLUGIN_ROOT = $pluginRoot
    $env:ROGUE_NATIVE_BRIDGE = '0'
    $hooks = (Get-Content -Raw (Join-Path $pluginRoot 'hooks\hooks.json') | ConvertFrom-Json).hooks

    foreach ($shell in 'powershell', 'cmd') {
        $requests.Clear()
        $env:USERPROFILE = Join-Path $sandbox "home $shell"
        New-Item -ItemType Directory -Path $env:USERPROFILE | Out-Null
        $session = $hooks.SessionStart.hooks.commandWindows
        $warning = Start-AsCodex $shell (@($session) -like '*warn.ps1*')[0] '{}'
        Check "$shell shows the missing key warning" 'True' ($warning.Output -like '*Not configured*')

        Set-Content -LiteralPath (Join-Path $env:USERPROFILE '.rogue-env') -Encoding Ascii -Value @(
            "export ROGUE_API_KEY='e2e-key'", "export ROGUE_ACTOR_EMAIL='e2e@rogue.security'",
            "export ROGUE_ACTOR_NAME='E2E'", "export ROGUE_BASE_URL='http://localhost:$port'")
        [void](Start-AsCodex $shell (@($session) -like '*heartbeat.ps1*')[0] '{}')
        for ($i = 0; $i -lt 150 -and -not (Get-RequestCount '/api/v1/hooks/status'); $i++) { Start-Sleep -Milliseconds 100 }
        Check "$shell sends the SessionStart heartbeat" '1' (Get-RequestCount '/api/v1/hooks/status')

        foreach ($event in $hooks.PSObject.Properties) {
            $command = (@($event.Value.hooks.commandWindows) -like '*hook.ps1*')[0]
            $result = Start-AsCodex $shell $command ('{"hook_event_name":"' + $event.Name + '","session_id":"e2e"}')
            Check "$shell runs $($event.Name)" '0' $result.ExitCode
            Check "$shell sends $($event.Name) to Rogue" '1' (Get-RequestCount '/api/v1/hooks/openai' "*`"$($event.Name)`"*")
        }
    }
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
if ($failures -eq 0) { Write-Host 'All end-to-end Codex hook tests passed.'; exit 0 }
Write-Host "$failures failure(s)."
exit 1
