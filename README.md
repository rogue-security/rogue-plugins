# Rogue Security — Claude Code Plugin

Real-time AI agent detection and response (AIDR) for [Claude Code](https://claude.com/code).
Observes every prompt, tool call, permission request, and subagent — flags
prompt injections, secret exfiltration, and destructive commands before they
reach production.

## Install

One-line installer (recommended):

**macOS / Linux:**

```bash
curl -fsSL https://raw.githubusercontent.com/qualifire-dev/rogue-plugins/main/install.sh | bash
```

**Windows** (PowerShell 5.1+, run as your normal user):

```powershell
iwr -useb https://raw.githubusercontent.com/qualifire-dev/rogue-plugins/main/install.ps1 | iex
```

Pass credentials via environment variables before the one-liner when running non-interactively:

```powershell
$env:ROGUE_API_KEY='rsk_xxx'; $env:ROGUE_ACTOR_EMAIL='you@co.com'; iwr -useb https://raw.githubusercontent.com/qualifire-dev/rogue-plugins/main/install.ps1 | iex
```

The one installer detects every supported coding agent and installs the matching
Rogue plugin into each — **Claude Code**, **OpenAI Codex**, **Cursor**,
**Gemini CLI**, **GitHub Copilot CLI**, **Google Antigravity**, **Kiro**,
**Snowflake Cortex Code** (CLI on macOS, Linux and Windows; Desktop on macOS and Windows), and
the **Grok CLI** (`grok`, the Grok Build TUI), **Pi** (pi.dev) and **OpenCode** (`opencode` and `opencode2`) —
writing the shared `~/.rogue-env` (`%USERPROFILE%\.rogue-env` on
Windows) once. On a machine whose `/etc/rogue/env` (`C:\ProgramData\rogue\env`)
already holds `ROGUE_API_KEY` it prompts for nothing and writes no user file:
that machine file is the one the hooks read, and its key is validated in place.
A machine file that is not root-owned (SYSTEM/Administrators on Windows) or is
writable by others is skipped by Kiro and the log shipper, so the installer
warns and falls back to the user file. Claude and Codex install through
their native plugin CLIs (`claude plugin install` / `codex plugin add`);
**Cursor has no plugin CLI**, so
its plugin is copied into `~/.cursor/plugins/local/rogue` from the release tarball;
**Gemini CLI** installs from the release tarball via its native
`gemini extensions install`. **Kiro** (IDE, CLI on both engines, Crew) has no
plugin CLI either: the bridge is copied to `~/.rogue/plugins/kiro` — outside every
Kiro path — and the installer writes the files that point Kiro at it
(`~/.kiro/hooks/rogue.json`, two Crew wrappers beside it, a hooks block merged
into every custom agent config, and a `rogue` agent that becomes the CLI default
only when none was set; see `plugins/kiro/README.md`). The installer validates
and writes your API key, confirms your actor identity, and on macOS/Linux
configures a `Rogue Security` status badge below the Claude prompt
(🟢 connected / 🔴 not set up).

On macOS, Linux, and WSL, `install.sh` requires Node.js to merge Kiro CLI 2.x agent hooks. Without Node.js, the installer skips those hooks and CLI 2.x sessions are not covered. Install Node.js and re-run the installer. The Windows `install.ps1` merge uses PowerShell and does not require Node.js.

To target specific agents instead of all detected ones, pass `--claude`, `--codex`,
`--cursor`, `--gemini`, `--copilot`, `--antigravity`, `--kiro`, `--cortex`, `--grok-build`, `--pi` and/or `--opencode` (PowerShell:
`-Claude` / `-Codex` / `-Cursor` / `-Gemini` / `-Copilot` / `-Antigravity` / `-Kiro` / `-Cortex` / `-GrokBuild` / `-Pi` / `-OpenCode`):

```bash
curl -fsSL https://raw.githubusercontent.com/qualifire-dev/rogue-plugins/main/install.sh | bash -s -- --cursor
```

For org-wide Cursor rollout, import this repo as a Cursor **Team Marketplace**
(Dashboard → marketplaces) — that is Cursor's native managed/auto-update path, separate
from the per-developer one-liner above.

Native Windows support requires no WSL or Git Bash: every hook ships both a POSIX
`sh` script and a PowerShell sibling, and exactly one runs per machine.

Manual install (inside Claude Code v2.1+):

```
/plugin marketplace add qualifire-dev/rogue-plugins
/plugin install rogue@rogue-marketplace
/rogue:setup
```

Get an API key at <https://app.rogue.security/settings/api-keys>.

## What it ships

```
.claude-plugin/plugin.json   — plugin manifest
hooks/hooks.json             — 11 lifecycle hooks; each fires an sh + a PowerShell entry
skills/setup/SKILL.md        — /rogue:setup slash command
skills/status/SKILL.md       — /rogue:status slash command
scripts/hook.sh              — POSIX-sh + curl dispatcher (macOS/Linux/WSL)
scripts/hook.ps1             — PowerShell dispatcher (native Windows)
scripts/setup.sh / setup.ps1 — credential storage helpers
```

### Hooks covered

`SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`,
`PostToolUseFailure`, `PermissionRequest`, `Stop`, `SessionEnd`,
`SubagentStart`, `SubagentStop`, `ConfigChange`.

All hooks are `type: "command"`. Each event registers **two** entries — a POSIX
`sh` one (`hook.sh`, for macOS/Linux/WSL) and a PowerShell one (`hook.ps1`, for
native Windows) — and exactly one does real work per machine (`hook.sh` stands
down under Git Bash so the PowerShell entry owns Windows). They read one env file
at runtime — the first of `/etc/rogue/env` / `C:\ProgramData\rogue\env` (MDM),
`${CLAUDE_PLUGIN_ROOT}/env` (bundled), and `~/.rogue-env` /
`%USERPROFILE%\.rogue-env` (per-user) that holds `ROGUE_API_KEY` — then POST the
event payload to
`https://api.rogue.security/api/v1/hooks/claude`.

If `ROGUE_API_KEY` is empty, hooks return `{}` (allow) — fail-open by design,
so Claude Code never hangs on Rogue infrastructure issues.

## Slash commands

| Command | Purpose |
| ------- | ------- |
| `/rogue:setup` | Walks through API-key entry, identity detection, and credential storage |
| `/rogue:status` | Pings the API, fetches active rulesets, shows mode + actor identity |

## Credentials

Credentials live in **one file**: `~/.rogue-env` (mode `600`). Hooks source it
on every fire — no shell-rc patching, no environment leakage to other tools.

```
export ROGUE_API_KEY=rsk_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
export ROGUE_ACTOR_EMAIL=you@company.com
export ROGUE_ACTOR_NAME='Your Name'
```

System-wide MDM deployment can drop the same exports into `/etc/rogue/env` —
hooks check that path first, and when it holds `ROGUE_API_KEY` they read no other
file. Values in the file in use override the process environment.

When the file in use carries no `ROGUE_ACTOR_*`, every hook resolves the actor
at fire time: `user.email` / `user.name` from
`${XDG_CONFIG_HOME:-~/.config}/git/config` then `~/.gitconfig` (read as files;
`git` itself is never run), then `<login>@<hostname>`. Every level is set by
the local user, so the actor is a self-reported label: authoritative
attribution is the API key's organization and the enrolled endpoint.

To revoke: `rm ~/.rogue-env` (per-user) or `sudo rm /etc/rogue/env` (MDM).

## False positive escape hatch

Prepend `rgx!` to any prompt to allow it through and mark the previous
detection as a false positive in the dashboard. Per-prompt only.

## Dashboard

<https://app.rogue.security/aidr>

## Requirements

- Claude Code v2.1+
- **macOS / Linux / WSL:** POSIX `sh` and `curl` on `PATH` (both present by default)
- **Windows:** PowerShell 5.1+ (built in). No WSL or Git Bash required — the
  PowerShell dispatcher uses `Invoke-WebRequest`. `git` is needed for the
  installer (Claude clones the marketplace).

## License

Proprietary. Copyright © Qualifire, Inc. All rights reserved. See [`LICENSE`](./LICENSE).

## Muse Code

The Muse bridge needs only bash and curl on macOS or Linux, or Windows PowerShell on Windows; it does not need Node.js, jq or Python. Install with `bash install.sh --muse` or `install.ps1 -Muse` after publishing the `rogue-plugin-muse.tar.gz` asset. From a checkout, `bash plugins/muse/scripts/install.sh` (or `install.ps1`) installs the local bundle; configure the existing trusted Rogue credential file first.

Rogue's hooks live in a Rogue-owned managed hooks file, `~/.rogue/plugins/muse/hooks.json`. The installer adds a single `managed_hooks_path` line to Muse's `settings.json` and changes nothing else. It refuses to replace a managed hooks path another tool already set, rejects settings that are not a JSON object, keeps a private backup and refuses concurrent runs. Start a new Muse session afterward. Check the wiring with `install.sh --status`. To uninstall, run `bash ~/.rogue/plugins/muse/scripts/install.sh --uninstall`; it removes the hooks file and Rogue's pointer, and keeps credentials.

Prompts, tool calls and permission requests can be denied. Post-tool denies stop further work after the tool has run. Stop and SubagentStop are audit-only. The HTTP bridge fails open after five seconds or on error responses, and Muse ignores output it cannot parse, all beneath Muse's six-second hook timeout. Native Muse 1.4.3 behavior was verified on macOS, and Muse 1.4.8 loaded the managed hooks file and enforced a prompt block. The Windows bridge is tested under PowerShell 7 on Linux; native Windows Muse and Linux native parity remain unverified. Logs are stored in `~/.rogue/logs/muse.log` and shipped through the existing hook-log transport.

## Snowflake Cortex Code

The Cortex Code bridge needs bash and curl on macOS or Linux, or built-in Windows PowerShell 5.1 on native Windows. Install with `bash install.sh --cortex` or `powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Cortex` after publishing the `rogue-plugin-cortex.tar.gz` asset. From a checkout, `bash plugins/cortex/scripts/install.sh` or `powershell -NoProfile -ExecutionPolicy Bypass -File plugins/cortex/scripts/install.ps1` installs the local bundle; configure the existing trusted Rogue credential file first.

One install covers the Cortex Code CLI and the Desktop app. Snowflake offers Desktop on macOS and Windows only. Both auto-load every plugin under `~/.snowflake/cortex/plugins/` (or `$CORTEX_HOME`, then `$SNOWFLAKE_HOME/cortex`), so the installer copies the bridge to `plugins/rogue-security` there and edits no settings file. It swaps the folder in from a staged copy, keeps the bridge's `env` file across reinstalls and refuses concurrent runs. On Windows the default is `%USERPROFILE%\.snowflake\cortex\plugins\rogue-security`; the machine credential file is `C:\ProgramData\rogue\env`. The Windows installer generates PowerShell hook commands in the installed plugin. Start a new Cortex Code session afterward. Check the install with `install.sh --status` or `install.ps1 -Status`. To uninstall, run `bash ~/.snowflake/cortex/plugins/rogue-security/scripts/install.sh --uninstall`; on Windows run the installed `scripts/install.ps1 -Uninstall`. It removes only the plugin folder, including a key stored in the bridge's own `env` file, and keeps `~/.rogue-env` and `/etc/rogue/env`.

Cortex Code uses Claude Code's hook protocol, so events go to `/api/v1/hooks/cortex`. Prompts, tool calls (including Snowflake SQL) and permission requests can be denied. Post-tool denies end the turn after the tool has run. Stop and SubagentStop are audit-only. Each hook has a ten-second Cortex Code timeout; the bridge's request stops after eight seconds and fails open on errors and on responses that are not JSON objects. Cortex Code runs no hooks when `disableAllHooks` is set, and in sandbox mode it skips hooks outside the project directory. Cortex Code CLI 1.2.41 and Desktop 1.25.4 were verified on macOS for prompt blocks and session events; tool-call denies are covered by API tests but have not been tested in a live model turn. Logs are stored in `~/.rogue/logs/cortex.log` and shipped through the existing hook-log transport.

## Grok CLI (Grok Build)

The Grok CLI bridge needs sh and curl on macOS or Linux (WSL included), or built-in Windows PowerShell 5.1 on native Windows. Install with `bash install.sh --grok-build` or `powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -GrokBuild` after publishing the `rogue-plugin-grok-build.tar.gz` asset. From a checkout, `bash plugins/grok-build/scripts/install.sh` or `powershell -NoProfile -ExecutionPolicy Bypass -File plugins/grok-build/scripts/install.ps1` installs the local bundle. The installer detects the Grok CLI by `bin/grok`, `config.toml` or `auth.json` in `$GROK_HOME` or `~/.grok` (`%USERPROFILE%\.grok`), or a `grok` on PATH that resolves into a `.grok` folder (on Windows also WinGet's `xAI.GrokBuild`), since other tools also ship a `grok`. A `~/.grok` that only Grok Build desktop created does not count.

The per-user install copies the bridge to `$GROK_HOME/rogue-security` (default `~/.grok/rogue-security`) and writes `$GROK_HOME/hooks/rogue-security.json` with absolute paths, beside the user's own hook files. It swaps the bridge in from a staged copy, keeps the bridge's `env` file across reinstalls and refuses concurrent runs. Grok runs these hooks in headless runs (`grok -p`) and in your home folder, but an interactive session in another folder runs them only after you trust it (`/hooks-trust` or `--trust`). Check the install with `bash "${GROK_HOME:-$HOME/.grok}/rogue-security/scripts/install.sh" --status`; on Windows, run the installed `scripts\install.ps1 -Status` in `%GROK_HOME%\rogue-security` (default `%USERPROFILE%\.grok\rogue-security`). To uninstall, run `bash "${GROK_HOME:-$HOME/.grok}/rogue-security/scripts/install.sh" --uninstall`; on Windows, run the installed `scripts/install.ps1 -Uninstall`. It removes only the hooks file and the bridge, and keeps `~/.rogue-env` and `/etc/rogue/env`.

On macOS and Linux, an MDM can run `sudo bash install.sh --managed --grok-build` instead. That command copies the bridge to `/Library/Rogue/grok-bridge` (`/opt/rogue/grok-bridge` on Linux) and writes the hooks into `/etc/grok/managed_config.toml`. Grok runs those hooks before folder trust and under `allow_managed_hooks_only`, and users cannot disable them. The installer writes that file only when it is absent or already Rogue's (its first line is Rogue's marker comment). If the file belongs to someone else, the installer leaves it unchanged, prints the `[[hooks.<Event>]]` entries to merge, and exits non-zero. The managed hooks read only the root-owned `/etc/rogue/env`, never a key in the bridge folder or the user's environment. A per-user bridge stands down while the managed file is Rogue's or holds Rogue's merged hooks, so each event is reported once. Uninstall with `sudo bash /Library/Rogue/grok-bridge/scripts/install.sh --managed --uninstall` (`/opt/rogue/grok-bridge` on Linux). Windows has no root-owned Grok layer, so it uses the per-user install only.

Grok uses Claude Code's hook protocol, so events go to `/api/v1/hooks/grok_build` with agent `grok_build_cli`. The bridge registers `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `SubagentStart` and `SubagentStop`. Grok has no `PermissionRequest`, and it cuts `SessionEnd` hooks short, so neither is registered. Grok also fires `Stop` at session shutdown; the bridge answers those locally and posts a `Stop` only when its `reason` is `end_turn` or absent. Each hook has a 15-second Grok timeout; the bridge's request stops after 12 seconds (10 seconds in the PowerShell bridge) and fails open on errors and on responses that are not JSON objects. Grok also runs Claude Code settings hooks, Claude plugin hooks and Cursor `hooks.json` matcher groups, so Rogue's Claude and Cursor bridges stand down when `GROK_HOOK_EVENT` is set and Rogue's Grok hooks are installed (`rogue-security.json` in the Grok hooks folder, or Rogue's entries in `/etc/grok/managed_config.toml`). Managed Claude and Cursor hooks (`ROGUE_HOOK_SOURCE=managed`) never stand down. Grok CLI 1.0.98 was verified on macOS with a mock model: the bridge relayed events, a tool-call deny blocked the shell command, and Claude and Cursor hooks did not post. Logs are stored in `~/.rogue/logs/grok_build.log` and shipped through the existing hook-log transport. Grok Build desktop is Cursor renamed and keeps using the Cursor plugin.

## Pi

Pi has no hook config, so Rogue ships a Pi extension, `rogue-security.js`, that sends each Pi event to the native bridge `~/.rogue/bin/rogue-hook` and applies Rogue's answer. Install with `bash install.sh --pi` or `powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Pi` (WSL: the Linux command inside the distro) after publishing the `rogue-plugin-pi.tar.gz` asset; from a checkout, `bash plugins/pi/scripts/install.sh` installs the local bundle. The installer detects Pi by `$PI_CODING_AGENT_DIR` or `~/.pi/agent`, or `pi` on PATH. It needs a Rogue API key and an organization with the rogue-hook binary turned on. It keeps a bridge at 0.3.0 or newer, otherwise downloads the version pinned in `plugins/pi/rogue-hook.json` through the Rogue API and checks its sha256, then writes `~/.rogue/plugins/pi/plugin.json` and, last, the extension into `<agent dir>/extensions/rogue-security.js`, where the agent dir is `$PI_CODING_AGENT_DIR` (`~` expanded) or `~/.pi/agent`. Check it with `bash plugins/pi/scripts/install.sh --status`; `--uninstall` removes the extension and `~/.rogue/plugins/pi` and keeps the shared bridge and credentials.

The extension sends `SessionStart`, `UserPromptSubmit` (typed prompts at `input`, and every expanded, queued or extension-sent message before Pi stores it), `PreToolUse`, `PostToolUse` (errors included), `Stop`, `PreCompact`, `PostCompact` and `SessionEnd` to `/api/v1/hooks/pi` with agent `pi_coding_agent`, and enforces denies, prompt blocks, steers, kills and agent instructions. It fails open, with one notice per session, when the bridge is missing, older than 0.3.0, not the user's, slow or unreadable. Pi 1.2.0 or newer is required. Logs go to `~/.rogue/logs/pi.log`.

## OpenCode

```bash
# macOS, Linux, WSL (inside the distro)
curl -fsSL https://raw.githubusercontent.com/rogue-security/rogue-plugins/main/install.sh | bash -s -- --opencode
```
```powershell
# Windows
irm https://raw.githubusercontent.com/rogue-security/rogue-plugins/main/install.ps1 -OutFile $env:TEMP\rogue.ps1; powershell -NoProfile -ExecutionPolicy Bypass -File $env:TEMP\rogue.ps1 -OpenCode
```

One plugin file covers OpenCode 1.x (`opencode`) and 2.x (`opencode2`). It runs the native bridge, `~/.rogue/bin/rogue-hook opencode <Event>`, for every event, so OpenCode needs `rogue-hook` at least the version pinned in `plugins/opencode/rogue-hook.json`. The installer downloads it when it is missing, asks an older one to update itself, and installs nothing when neither works. From a checkout, `bash plugins/opencode/scripts/install.sh` or `powershell -NoProfile -ExecutionPolicy Bypass -File plugins/opencode/scripts/install.ps1` installs the local bundle.

The per-user install writes `<config>/plugins/rogue-security.js` and the bridge folder `<config>/rogue-security`, where `<config>` is `$OPENCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/opencode`, else `~/.config/opencode` (`%USERPROFILE%\.config\opencode`). Check it with `bash <config>/rogue-security/scripts/install.sh --status` and remove it with `--uninstall` (PowerShell: `-Status`, `-Uninstall`). Uninstall keeps `~/.rogue-env`, `/etc/rogue/env` and the `rogue-hook` binary.

As root or an administrator, `install.sh --managed` (`install.ps1 -Managed`, or `sudo bash install.sh --managed --opencode` from the one-line installer) copies the plugin and its own `rogue-hook` to `rogue-security/` in OpenCode's managed folder (`/Library/Application Support/opencode`, `/etc/opencode`, `%ProgramData%\opencode`) and adds `"./rogue-security/plugin"` to the `plugin` list of the managed `opencode.json` or `opencode.jsonc`. An existing file is merged, comments included, and uninstall removes only that entry. A project's `-rogue-security`, `-rogue.managed` or `-*` does not unload it. The managed copy ignores the user's `~/.rogue-env`, so it needs the machine credential file (`/etc/rogue/env`, `%ProgramData%\rogue\env`). It removes per-user copies, and a per-user install is skipped while it is present.

Events go to `/api/v1/hooks/opencode`: `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Stop`, `SubagentStart`, `SubagentStop`, `SessionEnd`, and, in OpenCode 2.x, `PermissionRequest` for a permission the user would be asked for. Tool names and arguments are mapped to Claude Code's (`bash` to `Bash`, `apply_patch` to one `Edit` per file, MCP tools to `mcp__<server>__<tool>`), so the same rulesets apply. A block stops the prompt or tool call with the reason; a blocked tool result is replaced; a killed session is aborted. The plugin fails open when `rogue-hook` is missing, fails, times out after 20 seconds or answers with something that is not a JSON object, and logs to `~/.rogue/logs/opencode.log`. `opencode --pure` loads no plugins, managed ones included, and shell commands the user types with `!` are not hooked.

## Grok Bot

Grok Bot needs no install. A Cursor team admin points the team's Grok Bot inference hooks at `https://api.rogue.security/api/v1/hooks/grok-bot` with an `X-Rogue-Api-Key` header. See [`plugins/grok-bot/README.md`](./plugins/grok-bot/README.md).

## Cursor Cloud Agents

Cursor Cloud Agents run no plugin hooks, so the Cursor plugin sends no events from them. On the Cursor Enterprise plan, an admin adds the scripts in [`cursor-cloud/`](./cursor-cloud/README.md) as team hooks in the Cursor dashboard: `rogue-team-hook.sh` for Linux cloud agents and `rogue-team-hook.ps1` for Windows cloud agents. They need the `ROGUE_API_KEY` Cloud Agents secret and an organization with the rogue-hook binary turned on. On a cloud VM they install the pinned `rogue-hook` and give it each event. On a member's desktop, where Cursor also syncs team hooks, they do nothing.
