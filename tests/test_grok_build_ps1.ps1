# Grok CLI on Windows: install.ps1 writes the bridge and a hooks file under GROK_HOME, status and
# uninstall touch only Rogue's files, hook.ps1 relays or fails open, Stop posts only on a real turn
# end, and on Windows the Claude and Cursor bridges stand down inside Grok.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$script:fails = 0
$PsExe = (Get-Process -Id $PID).Path
$OnWindows = $PSVersionTable.PSVersion.Major -eq 5 -or $IsWindows
function Check { param([string]$Name, [scriptblock]$Test)
    $ok = $false; try { $ok = [bool](& $Test) } catch {}
    if ($ok) { Write-Host "ok   $Name" } else { Write-Host "FAIL $Name"; $script:fails++ }
}
function Read-Text { param([string]$Path) [IO.File]::ReadAllText($Path) }
# Only disposable copies skip machine credentials; production trust checks stay intact.
function Skip-MachineEnv { param([string]$Reader)
    $text = (Read-Text $Reader).Replace("`r`n", "`n")
    $text = $text.Replace('function Read-RogueEnvFile {' + "`n" + '    param([string]$Path)', 'function Read-RogueEnvFile {' + "`n" + '    param([string]$Path)' + "`n" + '    if ($Path -eq ''C:\ProgramData\rogue\env'') { return }')
    if (-not $text.Contains('    if ($Path -eq ''C:\ProgramData\rogue\env'') { return }')) { throw "Machine credential isolation was not applied to $Reader" }
    [IO.File]::WriteAllText($Reader, $text)
}
$H = Join-Path ([IO.Path]::GetTempPath()) ("grok-ps1 ' home-" + [IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $H | Out-Null
$Bundle = Join-Path $H 'bundle'
Copy-Item -LiteralPath ([IO.Path]::Combine($Repo, 'plugins', 'grok-build')) -Destination $Bundle -Recurse
Skip-MachineEnv ([IO.Path]::Combine($Bundle, 'scripts', 'env-file.ps1'))
function Run { param([string[]]$Arguments) $ErrorActionPreference = 'Continue'; & $PsExe -NoProfile -ExecutionPolicy Bypass -File ([IO.Path]::Combine($Bundle, 'scripts', 'install.ps1')) @Arguments *> $null; $LASTEXITCODE -eq 0 }
$env:USERPROFILE = $H
$env:GROK_HOME = Join-Path $H 'custom grok'
foreach ($name in 'ROGUE_API_KEY', 'ROGUE_BASE_URL', 'ROGUE_LOG_FILE', 'ROGUE_LOG_DIR', 'ROGUE_ACTOR_EMAIL', 'ROGUE_ACTOR_NAME', 'GROK_HOOK_EVENT', 'CLAUDE_CODE_ENTRYPOINT') { [Environment]::SetEnvironmentVariable($name, $null) }
$Root = Join-Path $env:GROK_HOME 'rogue-security'
$Hooks = [IO.Path]::Combine($env:GROK_HOME, 'hooks', 'rogue-security.json')
$Events = @('SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'Stop', 'SubagentStart', 'SubagentStop')
try {
    $env:ROGUE_INSTALL_LIB_ONLY = '1'
    . (Join-Path $Repo 'install.ps1')
    Remove-Item Env:ROGUE_INSTALL_LIB_ONLY
    Check 'no Grok install detected in an empty profile' { -not (Test-GrokBuildInstalled) }
    if ($env:OS -eq 'Windows_NT') {
        # WinGet's xAI.GrokBuild links grok.exe before the CLI has ever made its home.
        $links = [IO.Path]::Combine($H, 'AppData', 'Local', 'Microsoft', 'WinGet', 'Links')
        New-Item -ItemType Directory -Force -Path $links | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $links 'grok.exe'), [byte[]]@())
        $savedPath = $env:PATH
        $env:PATH = $links + [IO.Path]::PathSeparator + $env:PATH
        Check 'a WinGet grok marks a Grok install' { Test-GrokBuildInstalled }
        $env:PATH = $savedPath
        Remove-Item -LiteralPath (Join-Path $links 'grok.exe')
    }
    New-Item -ItemType Directory -Path (Join-Path $env:GROK_HOME 'build-desktop') | Out-Null
    Check 'a GROK_HOME Grok Build desktop left is not the Grok CLI' { -not (Test-GrokBuildInstalled) }
    [IO.File]::WriteAllText((Join-Path $env:GROK_HOME 'config.toml'), '')
    Check 'GROK_HOME with a config marks a Grok install' { Test-GrokBuildInstalled }

    $foreign = Join-Path (Split-Path $Hooks) 'mine.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $Hooks) | Out-Null
    [IO.File]::WriteAllText($foreign, '{"hooks":{}}')
    Check 'fresh install' { (Run @()) -and (Test-Path -LiteralPath (Join-Path $Root 'plugin.json')) }
    $doc = Read-Text $Hooks | ConvertFrom-Json
    Check 'hooks file: eight events, absolute -File command, 15 s, no SessionEnd' {
        $names = @($doc.hooks.PSObject.Properties.Name)
        $good = $names.Count -eq 8 -and -not ($names -contains 'SessionEnd')
        foreach ($event in $Events) {
            $h = @(@($doc.hooks.$event)[0].hooks)
            $want = "powershell -NoProfile -ExecutionPolicy Bypass -File `"$([IO.Path]::Combine($Root, 'scripts', 'hook.ps1'))`" $event"
            $good = $good -and $h.Count -eq 1 -and $h[0].command -ceq $want -and $h[0].timeout -eq 15
        }
        $good
    }
    Check 'status passes' { Run @('-Status') }
    [IO.File]::WriteAllText((Join-Path $Root 'env'), '# preserved credentials')
    Check 'repeat install preserves the bridge env' { (Run @()) -and (Read-Text (Join-Path $Root 'env')) -ceq '# preserved credentials' }
    Remove-Item -LiteralPath (Join-Path $Root 'env')
    New-Item -ItemType Directory -Path (Join-Path $env:GROK_HOME '.rogue-security.lock') | Out-Null
    Check 'concurrent install fails without losing the bridge' { -not (Run @()) -and (Run @('-Status')) }
    Remove-Item -Force -LiteralPath (Join-Path $env:GROK_HOME '.rogue-security.lock')
    Check 'no staging leftovers' { @(Get-ChildItem -Force -LiteralPath $env:GROK_HOME, (Split-Path $Hooks) | Where-Object { $_.Name -like '.rogue-security.*' }).Count -eq 0 }

    function Invoke-Hook { param([string]$EventName, [string]$Body = '{"tool_name":"run_terminal_command"}')
        $ErrorActionPreference = 'Continue'
        ($Body | & $PsExe -NoProfile -ExecutionPolicy Bypass -File ([IO.Path]::Combine($Root, 'scripts', 'hook.ps1')) $EventName | Out-String).Trim()
    }
    Check 'unconfigured hook allows and logs' { (Invoke-Hook 'PreToolUse') -eq '{}' -and ((Get-Content ([IO.Path]::Combine($H, '.rogue', 'logs', 'grok_build.log')) | Select-String 'provider=grok_build surface=grok_build_cli event=PreToolUse outcome=unconfigured').Count -ge 1) }

    $requests = Join-Path $H 'requests.jsonl'
    function Start-Mock { param([string]$Body, [int]$Status = 200)
        $port = Get-Random -Minimum 30000 -Maximum 40000
        $job = Start-Job -ArgumentList $port, $Body, $Status, $requests {
            param($port, $body, $status, $requests)
            $l = New-Object Net.HttpListener; $l.Prefixes.Add("http://localhost:$port/"); $l.Start()
            while ($true) {
                $pending = $l.GetContextAsync()
                while (-not $pending.Wait(200)) {}
                $c = $pending.GetAwaiter().GetResult()
                $reader = New-Object IO.StreamReader($c.Request.InputStream)
                $requestBody = $reader.ReadToEnd(); $reader.Dispose()
                if ($c.Request.Headers['x-rogue-event']) {
                    $record = @{ path = $c.Request.Url.AbsolutePath; agent = $c.Request.Headers['x-rogue-agent']; event = $c.Request.Headers['x-rogue-event']; body = $requestBody } | ConvertTo-Json -Compress
                    [IO.File]::AppendAllText($requests, $record + "`n")
                }
                $c.Response.StatusCode = $status
                $b = [Text.Encoding]::UTF8.GetBytes($body); $c.Response.OutputStream.Write($b, 0, $b.Length); $c.Response.Close()
            }
        }
        for ($i = 0; $i -lt 100; $i++) {
            try { Invoke-WebRequest -Uri "http://localhost:$port/" -Method Post -UseBasicParsing -TimeoutSec 1 | Out-Null; break }
            catch { if ($_.Exception.Response) { break }; Start-Sleep -Milliseconds 200 }
        }
        $envFile = Join-Path $H '.rogue-env'
        [IO.File]::WriteAllText($envFile, "ROGUE_API_KEY='rg_test'`nROGUE_BASE_URL='http://localhost:$port'`n")
        if (-not $OnWindows) { & chmod 600 $envFile }
        return $job
    }
    function Get-Requests { if (Test-Path -LiteralPath $requests) { @(Get-Content $requests | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() } }
    $deny = '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"no"}}'
    $job = Start-Mock $deny
    Check 'relays a native deny' { (Invoke-Hook 'PreToolUse') -eq $deny }
    Check 'posts to /api/v1/hooks/grok_build as grok_build_cli' { $r = @(Get-Requests)[-1]; $r.path -eq '/api/v1/hooks/grok_build' -and $r.agent -eq 'grok_build_cli' -and $r.event -eq 'PreToolUse' }
    Stop-Job $job; $job = Start-Mock '{}'
    $before = @(Get-Requests).Count
    Check 'a shutdown Stop is answered locally, never posted' { (Invoke-Hook 'Stop' '{"hook_event_name":"Stop","reason":"shutdown"}') -eq '{}' -and @(Get-Requests).Count -eq $before }
    Check 'a turn-end Stop is posted' { (Invoke-Hook 'Stop' '{"hook_event_name":"Stop", "reason": "end_turn"}') -eq '{}' -and (@(Get-Requests)[-1]).event -eq 'Stop' }
    foreach ($invalid in '<html>proxy</html>', '{not-json}', '[]', 'null') {
        Stop-Job $job; $job = Start-Mock $invalid
        Check "fails open on $invalid" { (Invoke-Hook 'PreToolUse') -eq '{}' }
    }
    Stop-Job $job; $job = Start-Mock $deny 500
    Check 'fails open on a server error' { (Invoke-Hook 'PreToolUse') -eq '{}' }

    if ($OnWindows) {
        # Grok runs Rogue's Claude and Cursor hooks too: inside Grok they allow and post nothing.
        Stop-Job $job; $job = Start-Mock $deny
        foreach ($plugin in @(@('rogue', 'CLAUDE_PLUGIN_ROOT'), @('cursor', 'CURSOR_PLUGIN_ROOT'))) {
            $copy = Join-Path $H "plugin-$($plugin[0])"
            Copy-Item -LiteralPath ([IO.Path]::Combine($Repo, 'plugins', $plugin[0])) -Destination $copy -Recurse
            Skip-MachineEnv ([IO.Path]::Combine($copy, 'scripts', 'env-file.ps1'))
            [Environment]::SetEnvironmentVariable($plugin[1], $copy)
            $env:CLAUDE_CODE_ENTRYPOINT = 'cli'; $env:GROK_HOOK_EVENT = 'pre_tool_use'
            $before = @(Get-Requests).Count
            $out = ('{"tool_name":"Bash"}' | & $PsExe -NoProfile -File ([IO.Path]::Combine($copy, 'scripts', 'hook.ps1')) PreToolUse | Out-String).Trim()
            Check "$($plugin[0]) hook.ps1 stands down inside Grok" { $out -eq '{}' -and @(Get-Requests).Count -eq $before }
            $savedGrokHome = $env:GROK_HOME; $env:GROK_HOME = Join-Path $H 'no-grok'
            $before = @(Get-Requests).Count
            '{"tool_name":"Bash"}' | & $PsExe -NoProfile -File ([IO.Path]::Combine($copy, 'scripts', 'hook.ps1')) PreToolUse | Out-Null
            Check "$($plugin[0]) hook.ps1 still reports under Grok without Rogue's Grok hooks" { @(Get-Requests).Count -gt $before }
            $env:GROK_HOME = $savedGrokHome
            Remove-Item Env:GROK_HOOK_EVENT, Env:CLAUDE_CODE_ENTRYPOINT
        }
    }
    Stop-Job $job
    Check 'fails open when unreachable' { (Invoke-Hook 'PreToolUse') -eq '{}' }
    Check 'uninstall removes only Rogue files' { (Run @('-Uninstall')) -and -not (Test-Path -LiteralPath $Root) -and -not (Test-Path -LiteralPath $Hooks) -and (Read-Text $foreign) -ceq '{"hooks":{}}' }
    Check 'status fails after uninstall' { -not (Run @('-Status')) }
} finally {
    Get-Job -ErrorAction SilentlyContinue | Remove-Job -Force -ErrorAction SilentlyContinue
    # The detached log shipper may still hold files under $H; a leftover temp folder is fine.
    Remove-Item -Recurse -Force $H -ErrorAction SilentlyContinue
}
if ($script:fails) { Write-Host "$($script:fails) failed"; exit 1 }
Write-Host 'all Grok CLI PowerShell tests passed'
