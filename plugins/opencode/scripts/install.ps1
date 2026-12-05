# Rogue Security - OpenCode installer for Windows (V1 `opencode`, V2 `opencode2`). Twin of install.sh.
# Per user: <config>\plugins\rogue-security.js and the bridge folder <config>\rogue-security, where <config> is
# OPENCODE_CONFIG_DIR, else XDG_CONFIG_HOME\opencode, else %USERPROFILE%\.config\opencode. Skipped when the managed
# copy is installed.
# -Managed (administrator): the bridge, the plugin (id rogue.managed) and its own rogue-hook.exe in
# %ProgramData%\opencode\rogue-security, writable only by administrators, registered by adding "./rogue-security/plugin"
# to the "plugin" list of the managed opencode.json(c). Removes the current user's per-user copy.
# Both need rogue-hook at least the version pinned in rogue-hook.json and fail without it.
param([switch]$Managed, [switch]$Uninstall, [switch]$Status)
$ErrorActionPreference = 'Stop'
$Entry = '"./rogue-security/plugin"'
$Source = Split-Path -Parent $PSScriptRoot
$UserHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$Utf8 = New-Object Text.UTF8Encoding($false)
$pinMatch = [regex]::Match([IO.File]::ReadAllText((Join-Path $Source 'rogue-hook.json')), '"version"\s*:\s*"([0-9][0-9.]*)"')
if (-not $pinMatch.Success) { throw "Missing or unreadable $(Join-Path $Source 'rogue-hook.json')" }
$Pin = $pinMatch.Groups[1].Value

$ManagedDir = if ($env:OPENCODE_TEST_MANAGED_CONFIG_DIR) { $env:OPENCODE_TEST_MANAGED_CONFIG_DIR } else { Join-Path $env:ProgramData 'opencode' }
$ManagedRoot = Join-Path $ManagedDir 'rogue-security'
$UserConfig = if ($env:OPENCODE_CONFIG_DIR) { $env:OPENCODE_CONFIG_DIR } elseif ($env:XDG_CONFIG_HOME) { Join-Path $env:XDG_CONFIG_HOME 'opencode' } else { [IO.Path]::Combine($UserHome, '.config', 'opencode') }
$UserPlugin = [IO.Path]::Combine($UserConfig, 'plugins', 'rogue-security.js')
if ($Managed) {
    $ConfigDir = $ManagedDir
    $Bin = [IO.Path]::Combine($ManagedRoot, 'bin', 'rogue-hook.exe')
} else {
    $ConfigDir = $UserConfig
    $Bin = [IO.Path]::Combine($UserHome, '.rogue', 'bin', 'rogue-hook.exe')
}
if (-not [IO.Path]::IsPathRooted($ConfigDir)) { throw "The OpenCode config directory must be an absolute path: $ConfigDir" }
$Root = Join-Path $ConfigDir 'rogue-security'

function Get-BinVersion {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try { $out = & $Path --version 2>$null } catch { return '' }
    $m = [regex]::Match("$out", '^rogue-hook ([0-9][0-9.]*)')
    if ($m.Success) { return $m.Groups[1].Value } else { return '' }
}
function Test-Binary {
    param([string]$Path)
    $v = Get-BinVersion $Path
    if (-not $v) { return $false }
    $a = @($v.Split('.') + @('0', '0', '0'))[0..2] | ForEach-Object { [int]$_ }
    $b = @($Pin.Split('.') + @('0', '0', '0'))[0..2] | ForEach-Object { [int]$_ }
    for ($i = 0; $i -lt 3; $i++) { if ($a[$i] -gt $b[$i]) { return $true }; if ($a[$i] -lt $b[$i]) { return $false } }
    return $true
}
function Test-AdminOwned {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    return (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value -in 'S-1-5-32-544', 'S-1-5-18'
}
# Administrators or SYSTEM own it and nobody else may write it; the administrator running this install counts too.
function Test-AdminOnly {
    param([string]$Path)
    if (-not (Test-AdminOwned $Path)) { return $false }
    $trusted = 'S-1-5-18', 'S-1-5-32-544', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $write = [Security.AccessControl.FileSystemRights]'WriteData, AppendData, WriteAttributes, WriteExtendedAttributes, Delete, ChangePermissions, TakeOwnership'
    return -not @((Get-Acl -LiteralPath $Path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band $write) -and
        -not ($_.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
        $_.IdentityReference.Value -notin $trusted
    }).Count
}
# The config loads the plugin; a commented-out entry doesn't.
function Test-Registered {
    param([string]$Path, [string]$Text)
    if (-not $PSBoundParameters.ContainsKey('Text')) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
        $Text = [IO.File]::ReadAllText($Path)
    }
    # Strings are matched first so a "//" inside one survives; comments are dropped.
    $text = [regex]::Replace($Text, '"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/', { param($m) if ($m.Value[0] -eq '"') { $m.Value } else { '' } })
    return $text.Contains($Entry)
}
# The managed copy counts only while it is complete, administrators own it, and the managed config still loads it.
function Test-ManagedPresent {
    return (Test-AdminOwned (Join-Path $ManagedRoot 'plugin\index.js')) -and (Test-AdminOwned (Join-Path $ManagedRoot 'bin\rogue-hook.exe')) -and (Test-Registered (Get-ManagedConfig))
}
# Owner Administrators, and a fresh ACL that inherits nothing: no grant a user added before the install survives.
function Protect-AdminOnly {
    param([string]$Path)
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$Path is a link. Remove it and run the installer again." }
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544')
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-32-545', 'ReadAndExecute')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule ([Security.Principal.SecurityIdentifier]$rule[0]), $rule[1], 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function Get-ManagedConfig {
    foreach ($name in 'opencode.json', 'opencode.jsonc') {
        $f = Join-Path $ManagedDir $name
        if (Test-Path -LiteralPath $f -PathType Leaf) { return $f }
    }
    return (Join-Path $ManagedDir 'opencode.json')
}

# Adds the entry to the top-level "plugin" list of a JSON or JSONC text, keeping everything else as written.
function Add-Entry {
    param([string]$Text)
    $depth = 0; $open = -1; $arr = -1; $key = ''; $colon = ''; $afterKey = $false; $start = 0
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        $next = if ($i + 1 -lt $Text.Length) { $Text[$i + 1] } else { [char]0 }
        if ($c -eq '/' -and $next -eq '/') { $i = $Text.IndexOf("`n", $i); if ($i -lt 0) { break }; continue }
        if ($c -eq '/' -and $next -eq '*') { $i = $Text.IndexOf('*/', $i + 2); if ($i -lt 0) { break }; $i++; continue }
        if ($c -eq '"') {
            $start = $i
            for ($i++; $i -lt $Text.Length -and $Text[$i] -ne '"'; $i++) { if ($Text[$i] -eq '\') { $i++ } }
            if ($depth -eq 1) { $key = $Text.Substring($start + 1, $i - $start - 1); $afterKey = $true }
            continue
        }
        if ([char]::IsWhiteSpace($c)) { continue }
        if ($c -eq ':') { $colon = if ($depth -eq 1 -and $afterKey) { $key } else { '' }; $afterKey = $false; continue }
        if ($c -eq '{' -or $c -eq '[') {
            if ($depth -eq 0 -and $c -eq '{' -and $open -lt 0) { $open = $i }
            if ($depth -eq 1 -and $c -eq '[' -and $colon -eq 'plugin' -and $arr -lt 0) { $arr = $i }
            $depth++; $colon = ''; $afterKey = $false; continue
        }
        if ($c -eq '}' -or $c -eq ']') { $depth-- }
        $colon = ''; $afterKey = $false
    }
    if ($arr -ge 0) {
        $sep = if ($Text.Substring($arr + 1) -match '^\s*\]') { '' } else { ', ' }
        return $Text.Insert($arr + 1, "$Entry$sep")
    }
    if ($open -lt 0) { return $null }
    $tail = if ($Text.Substring($open + 1) -match '^\s*\}') { "`n" } else { ',' }
    return $Text.Insert($open + 1, "`n  `"plugin`": [$Entry]$tail")
}
# Removes the entry, and the "plugin" line Add-Entry put before other keys. A list that was there keeps its "[]".
function Remove-Entry {
    param([string]$Text)
    $e = [regex]::Escape($Entry)
    $Text = [regex]::Replace($Text, "\r?\n  `"plugin`": \[$e\],", '')
    $Text = [regex]::Replace($Text, "$e\s*,[ \t]*", '')
    $Text = [regex]::Replace($Text, ",\s*$e", '')
    return $Text.Replace($Entry, '')
}
# Deletes a file or folder without following a link inside it, as Windows PowerShell 5.1's Remove-Item -Recurse
# would: a user can plant a junction under ProgramData.
function Remove-Tree {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer) { Remove-Item -LiteralPath $Path -Force }
    elseif ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { [IO.Directory]::Delete($Path) }
    else { [IO.Directory]::Delete($Path, $true) }
}
# Writes beside the target, then renames, so OpenCode never reads a half-written file.
function Write-Atomic {
    param([string]$Path, [string]$Text)
    $tmp = "$Path.rogue-tmp-$PID"
    # A leftover file keeps its own ACL through the write and the move; a new one inherits the folder's.
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($tmp, $Text, $Utf8)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

if ($Status) {
    if (-not $Managed -and (Test-ManagedPresent)) {
        Write-Output "The managed OpenCode copy is installed in $ManagedRoot; the per-user copy is not used. Run -Managed -Status."
        exit 0
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'plugin.json') -PathType Leaf)) { throw "Missing $(Join-Path $Root 'plugin.json')" }
    if ($Managed) {
        $index = Join-Path $Root 'plugin\index.js'
        if (-not ((Test-Path -LiteralPath $index) -and (Select-String -LiteralPath $index -Pattern '^const ID = "rogue.managed"$' -Quiet))) { throw "Missing or modified $index" }
        $config = Get-ManagedConfig
        if (-not (Test-Registered $config)) { throw "$config does not load $Entry" }
    } elseif (-not ((Test-Path -LiteralPath $UserPlugin) -and (Select-String -LiteralPath $UserPlugin -Pattern '^const ID = "rogue-security"$' -Quiet))) {
        throw "Missing or modified $UserPlugin"
    }
    if ($Managed -and -not (Test-AdminOwned $Bin)) { throw "$Bin is missing or not owned by administrators." }
    if (-not (Test-Binary $Bin)) { throw "$Bin is missing or older than rogue-hook $Pin." }
    Write-Output "OpenCode protection installed ($(if ($Managed) { 'managed' } else { 'per user' }), rogue-hook $(Get-BinVersion $Bin)). Start a new OpenCode session."
    exit 0
}

if ($Managed) {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { throw '-Managed must run as administrator.' }
} elseif (-not $Uninstall -and (Test-ManagedPresent)) {
    Write-Output "The managed OpenCode copy is installed in $ManagedRoot, so no per-user copy is installed."
    exit 0
}

New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null
# Users can create folders in ProgramData; one made before this install must not stay theirs. Rogue's own files are
# all written fresh below, so nothing a user planted inside is reused.
# Checked before the folder is hardened, which can drop permissions the config inherited from it.
$configText = $null
$configTrusted = $false
$untrusted = @()
if ($Managed) {
    foreach ($name in 'opencode.json', 'opencode.jsonc') {
        $f = Join-Path $ManagedDir $name
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        # Held open without write or delete sharing while it is read and checked, so the file checked is the file read;
        # only this text is merged later, so a file swapped in afterwards is never what gets kept.
        $fs = [IO.File]::Open($f, 'Open', 'Read', 'Read')
        try { $text = (New-Object IO.StreamReader($fs)).ReadToEnd(); $ok = Test-AdminOnly $f } finally { $fs.Dispose() }
        if (-not $ok) { $untrusted += $f } elseif (-not $configTrusted) { $configTrusted = $true; $configText = $text; $managedConfig = $f }
    }
    Protect-AdminOnly $ConfigDir
    # Hardening can drop the grant that made one untrusted, so they go now: a run that fails later must not leave a
    # retry looking at an administrators' file with a user's contents.
    foreach ($f in $untrusted) { Remove-Item -LiteralPath $f -Force }
    if (-not $configTrusted) { $managedConfig = Get-ManagedConfig }
    $now = Get-ManagedConfig
    if ((Test-Path -LiteralPath $now -PathType Leaf) -and $now -ne $managedConfig) { throw "A config file appeared in $ManagedDir during the install. Check $ManagedDir and run the installer again." }
}
# One installer at a time, so a concurrent run cannot lose the bridge's env file.
$Lock = Join-Path $ConfigDir '.rogue-security.lock'
# A lock left by a killed run is taken over after 10 minutes, so Fleet retries and updates are not stuck behind it.
if ((Test-Path -LiteralPath $Lock) -and (Get-Item -LiteralPath $Lock -Force).CreationTime -lt (Get-Date).AddMinutes(-10)) { Remove-Tree $Lock }
New-Item -ItemType Directory -Path $Lock -ErrorAction Stop | Out-Null
$New = Join-Path $ConfigDir ".rogue-security.new-$PID"
$Old = "$New.old"
$published = $false
$moved = $false
$Outcome = Join-Path $ConfigDir ".rogue-security.outcome-$PID"
try {
    if ($Uninstall) {
        if ($Managed) {
            $config = $managedConfig
            # A config a user created or may write is removed, not rewritten: an administrators' copy would promote it.
            if ((Test-Path -LiteralPath $config) -and -not $configTrusted) { Remove-Item -LiteralPath $config -Force }
            elseif ((Test-Path -LiteralPath $config) -and (Test-Registered -Text $configText)) {
                $text = Remove-Entry $configText
                # A config this installer created holds nothing else.
                if (($text -replace '\s', '') -in '{}', '{"plugin":[]}') { Remove-Item -LiteralPath $config -Force } else { Write-Atomic $config $text }
            }
        } elseif (Test-Path -LiteralPath $UserPlugin) { Remove-Item -LiteralPath $UserPlugin -Force }
        Remove-Tree $Root
        Write-Output "Removed Rogue OpenCode protection from $ConfigDir; shared credentials and the rogue-hook binary preserved."
        return
    }

    # Stage beside the destination, then swap, so OpenCode never loads a half-copied bridge.
    New-Item -ItemType Directory -Path $New | Out-Null
    # Administrators and SYSTEM write it; users only read and run it. Everything inside inherits this.
    if ($Managed) { Protect-AdminOnly $New }
    foreach ($item in 'plugin.json', 'rogue-hook.json', 'rogue-security.js', 'scripts') { Copy-Item -LiteralPath (Join-Path $Source $item) -Destination $New -Recurse -Force }
    # An update keeps a credential file placed in the bridge folder.
    # The managed copy reads its key only from the system env file: copied into this folder, a planted env would
    # become administrators' and trusted.
    if (-not $Managed -and (Test-Path -LiteralPath (Join-Path $Root 'env'))) { Copy-Item -LiteralPath (Join-Path $Root 'env') -Destination $New }

    $installer = [IO.Path]::Combine($New, 'scripts', 'native-bridge-install.ps1')
    $env:ROGUE_NATIVE_BRIDGE_RETRY = '0'
    $env:ROGUE_NATIVE_BRIDGE_OUTCOME = $Outcome
    if ($Managed) {
        New-Item -ItemType Directory -Force -Path (Join-Path $New 'plugin'), (Join-Path $New 'bin') | Out-Null
        $code = [IO.File]::ReadAllText((Join-Path $Source 'rogue-security.js')) -replace '(?m)^const ID = "rogue-security"(?=\r?$)', 'const ID = "rogue.managed"'
        if ($code -notmatch '(?m)^const ID = "rogue\.managed"\r?$') { throw 'Cannot mark the plugin as the managed copy' }
        [IO.File]::WriteAllText([IO.Path]::Combine($New, 'plugin', 'index.js'), $code, $Utf8)
        # The managed binary is updated only here, from the pin. The one already in place is kept only when its
        # copy, checked inside the admin-only folder, matches a pinned sha256.
        $kept = Join-Path $New 'bin\rogue-hook.exe'
        $pins = [regex]::Matches([IO.File]::ReadAllText((Join-Path $Source 'rogue-hook.json')), '"windows-[a-z0-9]+"\s*:\s*"([0-9a-f]{64})"') | ForEach-Object { $_.Groups[1].Value }
        if (Test-Path -LiteralPath $Bin -PathType Leaf) { Copy-Item -LiteralPath $Bin -Destination $kept }
        if ((Test-Path -LiteralPath $kept) -and ((Get-FileHash -Algorithm SHA256 -LiteralPath $kept).Hash.ToLowerInvariant() -notin $pins)) { Remove-Item -LiteralPath $kept -Force }
        if (-not (Test-Path -LiteralPath $kept)) {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $installer -Root $New -Dest (Join-Path $New 'bin')
            if (Test-Path -LiteralPath $kept) {
                # Moved in from a profile folder, it keeps that folder's ACL, which can lock users out of running it.
                # It takes this folder's ACL and is checked again here, where only administrators write.
                & icacls $kept /setowner '*S-1-5-32-544' | Out-Null
                $owned = $LASTEXITCODE -eq 0
                & icacls $kept /reset | Out-Null
                if (-not $owned -or $LASTEXITCODE -ne 0 -or (Get-FileHash -Algorithm SHA256 -LiteralPath $kept).Hash.ToLowerInvariant() -notin $pins) { Remove-Item -LiteralPath $kept -Force }
            }
        }
        $check = [IO.Path]::Combine($New, 'bin', 'rogue-hook.exe')
    } else {
        # A missing binary is installed from the pin; an older one updates itself from the Rogue API.
        if (-not (Test-Path -LiteralPath $Bin)) { & powershell -NoProfile -ExecutionPolicy Bypass -File $installer -Root $New -Dest (Split-Path $Bin) }
        elseif (-not (Test-Binary $Bin)) {
            $saved = $env:ROGUE_PLUGIN_ROOT, $env:CLAUDE_PLUGIN_ROOT
            $env:ROGUE_PLUGIN_ROOT = $null; $env:CLAUDE_PLUGIN_ROOT = $null
            try { & $Bin self-update claude 2>$null | Out-Null } catch {}
            $env:ROGUE_PLUGIN_ROOT, $env:CLAUDE_PLUGIN_ROOT = $saved
        }
        $check = $Bin
    }
    if (-not (Test-Binary $check)) {
        $why = if (Test-Path -LiteralPath $Outcome) { ([IO.File]::ReadAllText($Outcome) -split ';')[0].Trim() } else { '' }
        if ($why -match 'not served to this organization') { throw 'OpenCode protection needs the Rogue native bridge (rogue-hook), which this organization is not entitled to. Nothing was installed.' }
        $found = Get-BinVersion $check
        throw "OpenCode protection needs rogue-hook $Pin or later at $check (found: $(if ($found) { $found } else { 'none' })$(if ($why) { "; $why" })). Nothing was installed."
    }

    if (Test-Path -LiteralPath $Root) { Move-Item -LiteralPath $Root -Destination $Old }
    Move-Item -LiteralPath $New -Destination $Root
    $moved = $true

    if ($Managed) {
        $config = $managedConfig
        # A config a user created or may write is replaced, not merged: its other plugins would run for every user
        # under an administrators' file.
        if (-not $configTrusted) { Write-Atomic $config "{`n  `"plugin`": [$Entry]`n}`n" }
        else {
            $text = $configText
            if (-not (Test-Registered -Text $text)) {
                $text = Add-Entry $text
                if ($null -eq $text) { throw "$config has no top-level object to add the plugin to. Add $Entry to its `"plugin`" list by hand." }
            }
            # Rewritten even when unchanged, so a file a user created before the install becomes administrators'.
            Write-Atomic $config $text
        }
        $published = $true
        if (Test-Path -LiteralPath $UserPlugin) {
            if (Select-String -LiteralPath $UserPlugin -Pattern '^const ID = "rogue-security"$' -Quiet) {
                Remove-Item -LiteralPath $UserPlugin -Force
                $userRoot = Join-Path $UserConfig 'rogue-security'
                Remove-Tree $userRoot
                Write-Output "Removed the per-user copy in $UserConfig (the managed copy covers it)."
            }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $env:ProgramData 'rogue\env'))) { Write-Warning "$(Join-Path $env:ProgramData 'rogue\env') is missing; the managed hooks stay silent until it holds ROGUE_API_KEY." }
        Write-Output "Installed Rogue OpenCode protection for every user ($Root, registered in $config). Start a new OpenCode session."
    } else {
        New-Item -ItemType Directory -Force -Path (Split-Path $UserPlugin) | Out-Null
        Write-Atomic $UserPlugin ([IO.File]::ReadAllText((Join-Path $Source 'rogue-security.js')))
        $published = $true
        Write-Output "Installed Rogue OpenCode protection in $UserPlugin (bridge in $Root). Start a new OpenCode session."
    }
} finally {
    foreach ($path in $New, $Outcome) { try { Remove-Tree $path } catch { Write-Warning "Could not remove ${path}: $_" } }
    # Until the new bridge is published, a failure puts the previous one back, or removes a first install's.
    if (-not $published -and ($moved -or (Test-Path -LiteralPath $Old))) {
        try { if ($moved) { Remove-Tree $Root }; if (Test-Path -LiteralPath $Old) { Move-Item -LiteralPath $Old -Destination $Root } }
        catch { Write-Warning "Could not restore ${Root}; the previous bridge is kept in $Old." }
    }
    if ($published) { try { Remove-Tree $Old } catch { Write-Warning "Could not remove ${Old}: $_" } }
    try { Remove-Tree $Lock } catch { Write-Warning "Could not remove ${Lock}; remove it before the next install: $_" }
}
