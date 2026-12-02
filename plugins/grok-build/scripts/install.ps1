# Rogue Security - Grok CLI (Grok Build) hook installer for Windows.
# Copies the bridge to $GROK_HOME\rogue-security (default %USERPROFILE%\.grok) and writes
# $GROK_HOME\hooks\rogue-security.json, which Grok loads beside the user's own hook files.
# Windows has no root-owned Grok layer, so these hooks wait for folder trust like any user hook.
param([switch]$Uninstall, [switch]$Status)
$ErrorActionPreference = 'Stop'
$UserHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$GrokDir = if ($env:GROK_HOME) { $env:GROK_HOME } else { Join-Path $UserHome '.grok' }
if (-not [IO.Path]::IsPathRooted($GrokDir)) { throw "GROK_HOME must be an absolute path: $GrokDir" }
$Dest = Join-Path $GrokDir 'rogue-security'
$HooksFile = [IO.Path]::Combine($GrokDir, 'hooks', 'rogue-security.json')
$Source = Split-Path -Parent $PSScriptRoot
$Events = @('SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'Stop', 'SubagentStart', 'SubagentStop')
$Utf8 = New-Object Text.UTF8Encoding($false)
# Grok expands $VAR in hook commands, and the path sits inside a quoted argument.
if ($Dest -match '["$`]' -or $Dest -match '[\x00-\x1f]') { throw "Unsupported character in $Dest" }

function Get-HookCommand {
    param([string]$EventName)
    return "powershell -NoProfile -ExecutionPolicy Bypass -File `"$([IO.Path]::Combine($Dest, 'scripts', 'hook.ps1'))`" $EventName"
}
function Get-HooksJson {
    $map = [ordered]@{}
    foreach ($event in $Events) {
        $map[$event] = @([ordered]@{ hooks = @([ordered]@{ type = 'command'; command = (Get-HookCommand $event); timeout = 15 }) })
    }
    return ([ordered]@{ hooks = $map } | ConvertTo-Json -Depth 10)
}

if ($Status) {
    foreach ($file in 'plugin.json', 'scripts\hook.ps1', 'scripts\env-file.ps1', 'scripts\actor.ps1', 'scripts\git-identity.ps1', 'scripts\ship-logs.ps1') {
        if (-not (Test-Path -LiteralPath (Join-Path $Dest $file) -PathType Leaf)) { throw "Missing $(Join-Path $Dest $file)" }
    }
    if (-not (Test-Path -LiteralPath $HooksFile -PathType Leaf)) { throw "Missing $HooksFile" }
    $doc = [IO.File]::ReadAllText($HooksFile) | ConvertFrom-Json
    foreach ($event in $Events) {
        $hooks = @($doc.hooks.$event)[0].hooks
        if (@($hooks).Count -ne 1 -or $hooks[0].command -cne (Get-HookCommand $event) -or $hooks[0].timeout -ne 15) { throw "Missing or modified $event hook" }
    }
    Write-Output "Grok CLI hooks installed in $HooksFile. Interactive sessions run them only in folders you trust (/hooks-trust); grok -p and your home folder count as trusted."
    exit 0
}

New-Item -ItemType Directory -Force -Path $GrokDir, (Split-Path $HooksFile) | Out-Null
$Lock = Join-Path $GrokDir '.rogue-security.lock'
New-Item -ItemType Directory -Path $Lock -ErrorAction Stop | Out-Null
$New = Join-Path $GrokDir ".rogue-security.new-$PID"
$Old = "$New.old"
$Tmp = Join-Path (Split-Path $HooksFile) ".rogue-security.tmp-$PID"
try {
    if ($Uninstall) {
        foreach ($path in $HooksFile, $Dest) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
        Write-Output 'Removed Rogue Grok CLI hooks and their bridge; shared credentials and Grok settings preserved.'
    } else {
        if ($Source -ne $Dest) {
            # Stage beside the destination, then swap, so Grok never runs a half-copied bridge.
            New-Item -ItemType Directory -Path $New | Out-Null
            foreach ($item in 'plugin.json', 'scripts') { Copy-Item -LiteralPath (Join-Path $Source $item) -Destination $New -Recurse -Force }
            $envSource = if (Test-Path -LiteralPath (Join-Path $Dest 'env')) { $Dest } else { $Source }
            if (Test-Path -LiteralPath (Join-Path $envSource 'env')) { Copy-Item -LiteralPath (Join-Path $envSource 'env') -Destination $New }
            if (Test-Path -LiteralPath $Dest) { Move-Item -LiteralPath $Dest -Destination $Old }
            try { Move-Item -LiteralPath $New -Destination $Dest }
            catch {
                if ((Test-Path -LiteralPath $Old) -and -not (Test-Path -LiteralPath $Dest)) { Move-Item -LiteralPath $Old -Destination $Dest }
                throw
            }
        }
        # Grok reads every *.json in its hooks folder, so the file appears complete, by rename.
        [IO.File]::WriteAllText($Tmp, (Get-HooksJson), $Utf8)
        Move-Item -LiteralPath $Tmp -Destination $HooksFile -Force
        Write-Output "Installed Rogue Grok CLI hooks in $HooksFile (bridge in $Dest). Start a new grok session."
    }
} finally {
    foreach ($path in $New, $Tmp) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
    if ((Test-Path -LiteralPath $Old) -and (Test-Path -LiteralPath $Dest)) { Remove-Item -LiteralPath $Old -Recurse -Force }
    Remove-Item -LiteralPath $Lock -Recurse -Force
}
