# Rogue AIDR for Cursor Cloud Agents on Windows: a Cursor team hook. Twin of rogue-team-hook.sh,
# which holds the contract. Add it in the Cursor dashboard once for each event that README.md
# lists, for Windows. Windows PowerShell 5.1 runs it on a Windows cloud VM.
#
# The payload and the answer are copied as bytes, so no console code page changes them.

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

# The first download's pin. tests/test_cursor_cloud_ps1.ps1 fails until it matches plugins/pi/rogue-hook.json.
$Version = '0.3.0'
$Sha256 = @{
    'windows-amd64' = 'a0df955217ad3b8552cc5b8e395f0ffedc020cc92d2899a3497756ae55e0374b'
    'windows-arm64' = '2942e8acca0915f75f116d796833d853895ad082757410d4ca243fe6d43b806f'
}

# rogue-hook answers within its own 10 second API budget; a stuck one is killed and the event fails open.
$BridgeTimeoutMs = 30000

function Pass { [Console]::Out.Write('{}'); exit 0 }

# Windows cloud VMs keep their repositories in C:\agent\repos. A member's desktop has no such
# folder and no agent socket, and its Rogue plugin already sends the events.
if (-not $env:CURSOR_AGENT_SOCKET -and -not (Test-Path -LiteralPath 'C:\agent\repos' -PathType Container)) { Pass }
if (-not $env:ROGUE_API_KEY) { Pass }

$buffer = New-Object System.IO.MemoryStream
try { [Console]::OpenStandardInput().CopyTo($buffer) } catch { Pass }
$payload = $buffer.ToArray()
# A Windows PowerShell 5.1 caller on a UTF-8 console puts a byte order mark before the payload.
# It is not JSON, so neither the field reader nor rogue-hook gets it.
if ($payload.Length -ge 3 -and $payload[0] -eq 0xEF -and $payload[1] -eq 0xBB -and $payload[2] -eq 0xBF) {
    $payload = New-Object byte[] ($buffer.Length - 3)
    [Array]::Copy($buffer.GetBuffer(), 3, $payload, 0, $payload.Length)
}

# Returns the string value of a top-level payload field. A field inside tool input or file content
# must not change the event or the actor. The JSON reader streams the payload as XML elements.
function Get-RootString {
    param([string]$Name)
    try {
        $reader = [System.Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader($payload, [System.Xml.XmlDictionaryReaderQuotas]::Max)
        try {
            while ($reader.Read()) {
                if ($reader.Depth -eq 1 -and $reader.NodeType -eq 'Element' -and $reader.LocalName -ceq $Name -and $reader.GetAttribute('type') -eq 'string') {
                    return $reader.ReadElementContentAsString()
                }
            }
        } finally { $reader.Close() }
    } catch {}
    ''
}
try { Add-Type -AssemblyName System.Runtime.Serialization } catch {}
$event_ = Get-RootString 'hook_event_name'
$events = 'beforeSubmitPrompt', 'preToolUse', 'postToolUse', 'postToolUseFailure', 'beforeShellExecution',
    'afterShellExecution', 'beforeReadFile', 'afterFileEdit', 'subagentStart', 'subagentStop', 'preCompact',
    'afterAgentResponse', 'afterAgentThought', 'stop'
if ($events -cnotcontains $event_) { Pass }

$onWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
$home_ = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$rogueDir = Join-Path $home_ '.rogue'
$binDir = Join-Path $rogueDir 'bin'
$bin = Join-Path $binDir $(if ($onWindows) { 'rogue-hook.exe' } else { 'rogue-hook' })
$logPath = Join-Path $rogueDir 'hook-binary.log'
$stamp = Join-Path $rogueDir '.native-bridge-attempt'

function Say {
    param([string]$Msg)
    Add-Content -LiteralPath $logPath -Encoding UTF8 -Value "$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) rogue-hook ${Version}: $Msg"
}

function Install-Bridge {
    if (Test-Path -LiteralPath $bin -PathType Leaf) { return }
    # A failed attempt waits 15 minutes, so an organization without the binary pays one request.
    $last = Get-Item -Force -LiteralPath $stamp
    $now = (Get-Date).ToUniversalTime()
    if ($last -and $last.LastWriteTimeUtc -le $now -and $last.LastWriteTimeUtc -gt $now.AddSeconds(-900)) { return }
    Set-Content -LiteralPath $stamp -Value ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())

    if ($onWindows) {
        # Under x64 emulation on ARM64 the process environment says AMD64; the registry keeps the machine's own.
        $cpu = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
        if (-not $cpu) { $cpu = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE } }
        $os = 'windows'
        $arch = switch ($cpu) { 'AMD64' { 'amd64' } 'ARM64' { 'arm64' } default { '' } }
    } else {
        $os = if ($IsMacOS) { 'darwin' } else { 'linux' }
        $arch = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) { 'X64' { 'amd64' } 'Arm64' { 'arm64' } default { '' } }
    }
    $want = $Sha256["$os-$arch"]
    if (-not $want) { Say "no pinned sha256 for $os-$arch"; return }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {}
    $base = if ($env:ROGUE_BASE_URL) { $env:ROGUE_BASE_URL.TrimEnd('/') } else { 'https://api.rogue.security' }
    try {
        $resp = Invoke-RestMethod -Method Get -TimeoutSec 15 -Headers @{ 'x-rogue-api-key' = $env:ROGUE_API_KEY } `
            -Uri "$base/api/v1/hooks/download?version=$Version&os=$os&arch=$arch" -ErrorAction Stop
    } catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $detail = "$($_.ErrorDetails.Message)"
        # Windows PowerShell 5.1 can leave ErrorDetails empty; the body is still on the response.
        if (-not $detail) { try { $detail = (New-Object System.IO.StreamReader $_.Exception.Response.GetResponseStream()).ReadToEnd() } catch {} }
        if ($status -eq 404 -and $detail -match 'for this organization') { Say 'not served to this organization' }
        elseif ($status -eq 404) { Say "release $Version not found for $os-$arch" }
        else { Say "the download route answered $status" }
        return
    }
    if (-not $resp.url) { Say "no download URL for $os-$arch"; return }

    $tmp = Join-Path $binDir ".rogue-hook.$PID$(if ($onWindows) { '.exe' })"
    try {
        try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri $resp.url -OutFile $tmp -ErrorAction Stop } catch { Say 'download failed'; return }
        $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash.ToLowerInvariant()
        if ($got -ne $want) { Say "sha256 mismatch: got $got, pinned $want"; return }
        if (-not $onWindows) { & chmod 755 $tmp }
        # Catches a binary this VM cannot run before an event goes to it.
        $reported = ''
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo $tmp, '--version'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $probe = [System.Diagnostics.Process]::Start($psi)
            $read = $probe.StandardOutput.ReadToEndAsync()
            if ($probe.WaitForExit(10000)) { $reported = $read.Result.TrimEnd("`r", "`n") }
            else { try { $probe.Kill() } catch {}; [void]$probe.WaitForExit(5000) }
        } catch {}
        if ($reported -ne "rogue-hook $Version") { Say 'downloaded binary does not run here'; return }
        Move-Item -LiteralPath $tmp -Destination $bin -Force
        if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) { Say "cannot install $bin"; return }
        Remove-Item -LiteralPath $stamp -Force
        Say "installed ($os-$arch, Cursor cloud agent)"
    } finally {
        Remove-Item -LiteralPath $tmp -Force
    }
}

if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) {
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    # The events of a turn start together: the binary's own update lock lets one download while the
    # others wait for it. The lock closes before the binary runs, so its self-update can take it.
    $lock = $null
    try { $lock = [System.IO.File]::Open((Join-Path $rogueDir '.self-update.lock'), 'OpenOrCreate', 'ReadWrite', 'ReadWrite') } catch {}
    $locked = $false
    $deadline = (Get-Date).AddSeconds(60)
    while ($lock) {
        try { $lock.Lock(0, 1); $locked = $true; break }
        catch [System.IO.IOException] { if ((Get-Date) -gt $deadline) { break }; Start-Sleep -Milliseconds 200 }
        # No byte-range locks on this system (macOS): go on without one.
        catch { $locked = $true; break }
    }
    try { if ($locked) { Install-Bridge } } finally { if ($lock) { $lock.Dispose() } }
    if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) { Pass }
}

$psi = New-Object System.Diagnostics.ProcessStartInfo $bin, "cursor $event_"
$psi.UseShellExecute = $false
# AIDR attributes each event to a person by email. A cloud VM's login and git identity belong to
# the agent, so the person comes from the payload, else from the agent metadata.
if (-not $env:ROGUE_ACTOR_EMAIL) {
    $emailPattern = '^[A-Za-z0-9._%+-]+@[A-Za-z0-9._%+-]+$'
    $email = Get-RootString 'user_email'
    $curl = Get-Command curl.exe -CommandType Application | Select-Object -First 1
    foreach ($keyPath in 'turn/user-email', 'owner/user-email') {
        if ($email -cmatch $emailPattern -or -not $env:CURSOR_AGENT_SOCKET -or -not $curl) { break }
        $email = "$(& $curl.Source -s --max-time 2 --unix-socket $env:CURSOR_AGENT_SOCKET "http://cursor-agent/v1/meta-data/$keyPath" 2>$null | Select-Object -First 1)"
    }
    if ($email -cmatch $emailPattern) {
        $psi.EnvironmentVariables['ROGUE_ACTOR_EMAIL'] = $email
        if (-not $env:ROGUE_ACTOR_NAME) { $psi.EnvironmentVariables['ROGUE_ACTOR_NAME'] = $email.Split('@')[0] }
    }
}
$psi.CreateNoWindow = $true
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
# Windows PowerShell 5.1 writes the console input encoding's byte order mark into a child's stdin
# as the child starts. Without the mark the bridge gets the payload as it came.
$consoleInput = $null
if ($PSVersionTable.PSVersion.Major -lt 6) {
    try { $consoleInput = [Console]::InputEncoding; [Console]::InputEncoding = New-Object System.Text.UTF8Encoding $false } catch {}
}
try { $proc = [System.Diagnostics.Process]::Start($psi) } catch { Pass }
finally { if ($consoleInput) { try { [Console]::InputEncoding = $consoleInput } catch {} } }
$answer = New-Object System.IO.MemoryStream
$copyOut = $proc.StandardOutput.BaseStream.CopyToAsync($answer)
$clock = [System.Diagnostics.Stopwatch]::StartNew()
# A bridge that stops reading fills the pipe, so the write runs on its own and shares the deadline.
$sent = $true
try { $sent = $proc.StandardInput.BaseStream.WriteAsync($payload, 0, $payload.Length).Wait($BridgeTimeoutMs) } catch {}
if ($sent) { try { $proc.StandardInput.Close() } catch {} }
$left = [int][Math]::Max(0, $BridgeTimeoutMs - $clock.ElapsedMilliseconds)
if (-not $sent -or -not $proc.WaitForExit($left)) { try { $proc.Kill() } catch {}; Say "rogue-hook stopped after $($BridgeTimeoutMs / 1000)s on $event_"; Pass }
[void]$copyOut.Wait(2000)
$bytes = $answer.ToArray()
$stdout = [Console]::OpenStandardOutput()
$stdout.Write($bytes, 0, $bytes.Length)
$stdout.Flush()
exit $proc.ExitCode
