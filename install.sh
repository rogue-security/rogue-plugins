#!/usr/bin/env bash
#
# Rogue Security — one-line installer for Claude Code.
#
#   curl -fsSL https://raw.githubusercontent.com/rogue-security/rogue-plugins/main/install.sh | bash
#
# Installs the Rogue Security AIDR plugin through the official Claude CLI
# (marketplace add + plugin install), validates and stores your API key,
# confirms your actor identity, and configures a status badge below the prompt.
#
# Unlike the runtime hooks (which fail OPEN so Claude Code never hangs on Rogue
# infrastructure), this installer fails LOUD: it is a deliberate user action and
# a half-finished install should be visible, not silent.
#
# Env knobs:
#   ROGUE_NON_INTERACTIVE=1   no prompts (used by auto-update.sh re-invocation)
#   ROGUE_API_KEY=...         pre-seed the API key (skips the prompt; ignored when
#                             /etc/rogue/env already holds one — that file is read alone)
#   ROGUE_ACTOR_EMAIL=...     pre-seed actor identity
#   ROGUE_ACTOR_NAME=...
#   ROGUE_PLUGIN_REPO=...     marketplace source (default below)
#   ROGUE_PLUGIN_VERSION=...  release to install instead of the latest (a signed
#                             copy of this script pins its own and ignores this)
#   ROGUE_BASE_URL=...        API base for key validation (default below)
#   ROGUE_NO_STATUSLINE=1     skip the status-badge setup
#   NO_COLOR=1                disable ANSI color
#
# CLI flags (equivalent to the env knobs; pass after `bash -s --`):
#   curl -fsSL .../install.sh | bash -s -- --api-key="rg_xxx" --non-interactive
#
#   --claude               install only for Claude Code (repeatable with the others)
#   --codex                install only for OpenAI Codex
#   --cursor               install only for Cursor
#   --gemini               install only for Gemini CLI
#   --copilot              install only for GitHub Copilot CLI
#   --antigravity          install only for Google Antigravity
#   --muse                 install only for Muse Code
#   --cortex               install only for Snowflake Cortex Code (CLI and Desktop)
#   --kiro                 install only for Kiro (IDE, CLI on both engines, Crew)
#   --grok-build           install only for the Grok CLI (Grok Build TUI, `grok`)
#   --pi                   install only for Pi (pi.dev)
#   --opencode             install only for OpenCode (`opencode` and `opencode2`)
#                          (no agent flag = auto-detect and install for every agent found)
#   --api-key=KEY          same as ROGUE_API_KEY
#   --actor-email=EMAIL    same as ROGUE_ACTOR_EMAIL
#   --actor-name=NAME      same as ROGUE_ACTOR_NAME
#   --non-interactive      same as ROGUE_NON_INTERACTIVE=1
#   --no-statusline        same as ROGUE_NO_STATUSLINE=1
#   --plugin-repo=OWNER/R  same as ROGUE_PLUGIN_REPO
#   --base-url=URL         same as ROGUE_BASE_URL
#   --managed              as root (MDM): put the Claude Code hooks in its managed
#                          settings for every user instead of a per-user plugin, so they
#                          also run under --bare and disableAllHooks. macOS and Linux.
#                          With --grok-build, the Grok CLI hooks go into
#                          /etc/grok/managed_config.toml instead (with --claude too, both).
#                          With --opencode, the OpenCode plugin goes into its managed config.
#   --status | --uninstall with --opencode (and --managed for the managed copy): check or
#                          remove the OpenCode protection instead of installing it.
#   -h | --help            print this and exit
#
# Note: a key on the command line is visible in `ps` and shell history. For
# unattended/MDM installs the env-var form (ROGUE_API_KEY=...) is preferable.
#
set -u

# A base URL that ends in a slash composes "//api/v1/..." on every request, which
# the API does not route. Applied wherever the value can enter.
trim_base_url() {
  while [ "${ROGUE_BASE_URL%/}" != "$ROGUE_BASE_URL" ]; do ROGUE_BASE_URL="${ROGUE_BASE_URL%/}"; done
}

# ── Config ──────────────────────────────────────────────────────────────────
ROGUE_PLUGIN_REPO="${ROGUE_PLUGIN_REPO:-rogue-security/rogue-plugins}"
# Empty here. The release-signing workflow fills both lines by text substitution, so keep
# each on its own line. A pinned release beats ROGUE_PLUGIN_VERSION and releases/latest;
# the hashes are space-separated asset=sha256hex pairs, one per archive the release carries.
ROGUE_PINNED_RELEASE=""
ROGUE_PINNED_SHA256=""
ROGUE_BASE_URL_DEFAULT="https://api.rogue.security"
BASE_URL_EXPLICIT=0
[ -z "${ROGUE_BASE_URL:-}" ] || BASE_URL_EXPLICIT=1
ROGUE_BASE_URL="${ROGUE_BASE_URL:-$ROGUE_BASE_URL_DEFAULT}"
trim_base_url
MARKETPLACE_NAME="rogue-marketplace"
PLUGIN_NAME="rogue"
CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
STATUSLINE_PATH="$CONFIG_DIR/hooks/rogue-statusline.sh"
SETTINGS_PATH="$CONFIG_DIR/settings.json"
ENV_FILE="$HOME/.rogue-env"
MACHINE_ENV_FILE="/etc/rogue/env"

NON_INTERACTIVE="${ROGUE_NON_INTERACTIVE:-0}"
# Explicit agent selection via --claude/--codex/--cursor. Empty = auto-detect all.
WANT=""
MANAGED=0
PLUGIN_OP=
# Bind the controlling terminal to fd 3 once, so prompts work even under
# `curl | bash` (where stdin is the script, not the keyboard). If /dev/tty
# can't be opened (no terminal, or a sandbox that reports "Device not
# configured"), fall back to non-interactive instead of crashing.
if { exec 3</dev/tty; } 2>/dev/null; then
  HAVE_TTY=1
else
  HAVE_TTY=0
  NON_INTERACTIVE=1
fi

# ── Colors / log helpers ──────────────────────────────────────────────────────
if [ -n "${NO_COLOR:-}" ] || [ ! -t 2 ]; then
  C_RESET=''; C_TEAL=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_DIM=''
else
  C_RESET=$'\033[0m'; C_TEAL=$'\033[38;2;74;176;227m'; C_GREEN=$'\033[38;5;40m'
  C_YELLOW=$'\033[38;5;220m'; C_RED=$'\033[38;5;196m'; C_DIM=$'\033[2m'
fi

ok()   { printf '%s✓%s %s\n'  "$C_GREEN"  "$C_RESET" "$*" >&2; }
note() { printf '%s•%s %s\n'  "$C_DIM"    "$C_RESET" "$*" >&2; }
warn() { printf '%s!%s %s\n'  "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s✗ %s%s\n'  "$C_RED"    "$*" "$C_RESET" >&2; exit 1; }

# Prompt on the terminal (fd 3) and read one line. We print the prompt ourselves
# to stderr (NOT via `read -p`, whose prompt would be swallowed by stderr
# redirection) so it's always visible. Returns non-zero when there's no terminal
# (HAVE_TTY=0) or on EOF — callers must fall back rather than loop.
ask() { # ask <varname> <prompt> [-s]
  local __var="$1" __prompt="$2" __silent="${3:-}"
  [ "$HAVE_TTY" = "1" ] || return 1
  printf '%s' "$__prompt" >&2
  if [ "$__silent" = "-s" ]; then
    read -r -s "$__var" <&3 || return 1
    printf '\n' >&2
  else
    read -r "$__var" <&3 || return 1
  fi
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# ── Release archives ──────────────────────────────────────────────────────────
release_asset_url() { # release_asset_url <asset>
  local release="${ROGUE_PINNED_RELEASE:-${ROGUE_PLUGIN_VERSION:-}}"
  if [ -n "$release" ]; then
    printf 'https://github.com/%s/releases/download/%s/%s' "$ROGUE_PLUGIN_REPO" "$release" "$1"
  else
    printf 'https://github.com/%s/releases/latest/download/%s' "$ROGUE_PLUGIN_REPO" "$1"
  fi
}

# verify_release_asset <asset> <file>: a no-op unless this copy is pinned. Then an archive
# the pin does not name is refused (non-zero, so its agent is skipped) and a hash mismatch
# stops the whole run: the release or the download has been tampered with.
verify_release_asset() {
  local asset="$1" file="$2" pair want="" got
  [ -n "$ROGUE_PINNED_RELEASE" ] || return 0
  for pair in $ROGUE_PINNED_SHA256; do
    [ "${pair%%=*}" = "$asset" ] && want="${pair#*=}"
  done
  if [ -z "$want" ]; then
    rm -f "$file"
    warn "$asset has no pinned SHA-256 in release $ROGUE_PINNED_RELEASE — refusing it."
    return 1
  fi
  got="$(sha256sum "$file" 2>/dev/null || shasum -a 256 "$file" 2>/dev/null)"
  got="${got%% *}"
  if [ "$got" != "$want" ]; then
    rm -f "$file"
    die "$asset does not match the SHA-256 pinned for release $ROGUE_PINNED_RELEASE (expected $want, got ${got:-no sha256sum or shasum}). Nothing from it was installed."
  fi
}

# ── Agent detection (extensible probe) ────────────────────────────────────────
# main() detects each agent via `have_cmd <bin>` and runs its installer. Add an
# agent = one detect line in main() + one `<id>_install_plugin` function.
#
#   id           label                detect                              installer
#   ───────────  ───────────────────  ──────────────────────────────────  ───────────────────
#   claude       Claude Code          command:claude                      install_claude      ← implemented
#   codex        Codex CLI            command:codex                       install_codex       ← implemented
#   cursor       Cursor               command:cursor|~/.cursor            install_cursor      ← implemented
#   gemini       Gemini CLI           command:gemini                      install_gemini      ← implemented
#   copilot      Copilot CLI          command:copilot                     install_copilot     ← implemented
#   antigravity  Google Antigravity   command:agy|~/.gemini/antigravity*  install_antigravity ← implemented
#   kiro         Kiro (IDE/CLI/Crew)  command:kiro-cli|Kiro.app|~/.kiro    install_kiro        ← implemented
#
# Claude, Codex, and Copilot install via their native plugin CLIs (which git-clone
# the marketplace). Cursor has NO plugin CLI — install is a file copy into
# ~/.cursor/plugins/local/rogue. So install_cursor downloads the release tarball
# and copies the plugin tree (see cursor_install_plugin). Gemini HAS a native
# extension CLI but expects the manifest at a source root — so gemini_install_extension
# downloads the release tarball (whose top dir IS the extension) and runs
# `gemini extensions install <dir>` (see gemini_install_extension). Copilot reads
# BOTH .github/plugin/marketplace.json AND .claude-plugin/marketplace.json from the
# monorepo, so its marketplace uses a DISTINCT name (rogue-copilot) and the install
# targets rogue@rogue-copilot to avoid resolving to the Claude plugin. Antigravity is
# a copy-a-directory install (into ~/.gemini/config/plugins/rogue) PLUS the native
# `agy plugin install` when the `agy` CLI is present (see antigravity_install_plugin).
# Kiro has no plugin CLI either: the bridge is copied under ~/.rogue/plugins/kiro and
# the installer writes the hook files that point Kiro at it (see kiro_install_plugin).

# A pinned copy adds the marketplace at the release tag: Claude and Copilot take
# owner/repo#ref, Codex takes --ref. A marketplace that is already registered keeps the
# source it was added with; the refresh below then follows that source.
add_and_refresh_marketplace() {
  local cli="$1" refresh_command="$2" marketplace="$3" add_err source="$ROGUE_PLUGIN_REPO" ref=""
  if [ -n "$ROGUE_PINNED_RELEASE" ]; then
    if [ "$cli" = codex ]; then ref="$ROGUE_PINNED_RELEASE"; else source="$source#$ROGUE_PINNED_RELEASE"; fi
  fi
  note "Adding marketplace ${C_DIM}$source${ref:+ --ref $ref}${C_RESET}"
  add_err="$("$cli" plugin marketplace add "$source" ${ref:+--ref "$ref"} 2>&1)" && add_err=""
  if "$cli" plugin marketplace "$refresh_command" "$marketplace" >/dev/null 2>&1; then
    ok "Marketplace up to date"
  else
    warn "Could not refresh the $cli marketplace — the plugin may stay at its current version"
    [ -n "$add_err" ] && note "${C_DIM}${add_err}${C_RESET}"
  fi
}

update_or_install_plugin() {
  local cli="$1" plugin_slug="$2" installed_plugins
  installed_plugins="$("$cli" plugin list 2>/dev/null)" \
    || die "$cli plugin list failed. Run '$cli plugin list' to see the error."
  if printf '%s\n' "$installed_plugins" | grep -qF "$plugin_slug"; then
    "$cli" plugin update "$plugin_slug" >/dev/null 2>&1 \
      || die "$cli plugin update failed. Run '$cli plugin update $plugin_slug' to see the error."
    ok "Plugin updated"
  else
    "$cli" plugin install "$plugin_slug" >/dev/null 2>&1 \
      || die "$cli plugin install failed. Run '$cli plugin install $plugin_slug' to see the error."
    ok "Plugin installed"
  fi
}

# ── Marketplace + plugin install (Claude) ─────────────────────────────────────
claude_install_plugin() {
  add_and_refresh_marketplace claude update "$MARKETPLACE_NAME"
  note "Installing plugin ${C_DIM}${PLUGIN_NAME}@${MARKETPLACE_NAME}${C_RESET}"
  update_or_install_plugin claude "${PLUGIN_NAME}@${MARKETPLACE_NAME}"
}

# ── Marketplace + plugin install (Codex) ──────────────────────────────────────
# Same monorepo: Codex reads .agents/plugins/marketplace.json, Claude reads
# .claude-plugin/marketplace.json — both name the marketplace `rogue-marketplace`
# and the plugin `rogue`, so the slug and `${PLUGIN_NAME}@${MARKETPLACE_NAME}` match.
codex_install_plugin() {
  add_and_refresh_marketplace codex upgrade "$MARKETPLACE_NAME"
  note "Installing plugin ${C_DIM}${PLUGIN_NAME}@${MARKETPLACE_NAME}${C_RESET}"
  if codex plugin add "${PLUGIN_NAME}@${MARKETPLACE_NAME}" >/dev/null 2>&1; then
    ok "Plugin installed"
  else
    die "codex plugin add failed. Run 'codex plugin add ${PLUGIN_NAME}@${MARKETPLACE_NAME}' to see the error."
  fi
}

# ── Marketplace + plugin install (GitHub Copilot CLI) ─────────────────────────
# Copilot has a native plugin CLI (`copilot plugin marketplace add` +
# `copilot plugin install NAME@MARKETPLACE`) that git-clones the marketplace —
# same model as Claude/Codex. But Copilot reads BOTH .github/plugin/marketplace.json
# (native) and .claude-plugin/marketplace.json (which points at the Claude plugin),
# so the Copilot marketplace uses a DISTINCT name (rogue-copilot) and we install
# rogue@rogue-copilot to disambiguate.
COPILOT_MARKETPLACE_NAME="rogue-copilot"
copilot_install_plugin() {
  add_and_refresh_marketplace copilot update "$COPILOT_MARKETPLACE_NAME"
  note "Installing plugin ${C_DIM}${PLUGIN_NAME}@${COPILOT_MARKETPLACE_NAME}${C_RESET}"
  update_or_install_plugin copilot "${PLUGIN_NAME}@${COPILOT_MARKETPLACE_NAME}"
}

# ── File-copy install (Cursor) ────────────────────────────────────────────────
# Cursor has no plugin CLI and no marketplace-add command — the only programmatic
# install is dropping the plugin tree into ~/.cursor/plugins/local/<name>. So we
# download the release tarball, extract it, and copy plugins/cursor/ into place
# (mirrors rogue-plugin-cursor/install.sh). Re-running overwrites — safe upgrade.
# The Team Marketplace (.cursor-plugin/marketplace.json) is the separate, admin-
# driven managed/auto-update path; this one-liner does not touch it.
CURSOR_INSTALL_DIR="$HOME/.cursor/plugins/local/${PLUGIN_NAME}"
# Returns non-zero (never `die`s) so a missing release asset or transient download
# failure can't abort the whole installer — Cursor is auto-detected from ~/.cursor,
# which is present for almost every developer, so a hard failure here would break
# the Claude/Codex installs that ran first. install_cursor() warns on a non-zero
# return and the run continues.
cursor_install_plugin() {
  local tmp asset url src
  asset="rogue-plugin-cursor.tar.gz"
  url="$(release_asset_url "$asset")"

  tmp="$(mktemp -d)" || { warn "Could not create a temp dir for the Cursor download."; return 1; }
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  note "Downloading plugin ${C_DIM}${asset}${C_RESET}"
  if ! curl -fsSL --max-time 60 -o "$tmp/p.tar.gz" "$url"; then
    warn "Cursor plugin asset not available yet ($url) — skipping Cursor. Re-run the installer once it's published."
    return 1
  fi
  verify_release_asset "$asset" "$tmp/p.tar.gz" || return 1
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/p.tar.gz" -C "$tmp/extract" \
    || { warn "Could not extract the Cursor plugin tarball — skipping Cursor."; return 1; }

  # The tarball stages a top dir (rogue-plugin-cursor/) containing plugins/cursor/.
  src="$(find "$tmp/extract" -type d -path '*/plugins/cursor' | head -1)"
  [ -n "$src" ] && [ -f "$src/.cursor-plugin/plugin.json" ] \
    || { warn "Cursor plugin manifest missing in download — skipping Cursor."; return 1; }

  mkdir -p "$(dirname "$CURSOR_INSTALL_DIR")"
  rm -rf "$CURSOR_INSTALL_DIR"
  mkdir -p "$CURSOR_INSTALL_DIR"
  cp -R "$src/." "$CURSOR_INSTALL_DIR/"
  ok "Plugin installed → ${C_DIM}$CURSOR_INSTALL_DIR${C_RESET}"
}

# ── Native-extension install (Gemini CLI) ─────────────────────────────────────
# Gemini has a native extension CLI, but `gemini extensions install <github-url>`
# expects gemini-extension.json at the SOURCE ROOT — which the monorepo root is
# not. So we download the release tarball (whose top dir IS the extension, with
# the manifest at its root — see scripts/build-release.sh), extract it, and run
# `gemini extensions install <extracted-dir>`. Gemini makes its own managed copy
# under ~/.gemini/extensions/rogue, so the temp dir is disposable. Re-running
# upgrades (uninstall-then-install). Returns non-zero (never `die`s) so a missing
# asset can't abort a run that already installed the other agents.
gemini_install_extension() {
  local tmp asset url src
  asset="rogue-plugin-gemini.tar.gz"
  url="$(release_asset_url "$asset")"

  tmp="$(mktemp -d)" || { warn "Could not create a temp dir for the Gemini download."; return 1; }
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  note "Downloading extension ${C_DIM}${asset}${C_RESET}"
  if ! curl -fsSL --max-time 60 -o "$tmp/p.tar.gz" "$url"; then
    warn "Gemini extension asset not available yet ($url) — skipping Gemini. Re-run the installer once it's published."
    return 1
  fi
  verify_release_asset "$asset" "$tmp/p.tar.gz" || return 1
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/p.tar.gz" -C "$tmp/extract" \
    || { warn "Could not extract the Gemini extension tarball — skipping Gemini."; return 1; }

  # The tarball stages a top dir (rogue-plugin-gemini/) whose ROOT is the extension.
  src="$(find "$tmp/extract" -type f -name gemini-extension.json | head -1)"
  [ -n "$src" ] || { warn "Gemini manifest missing in download — skipping Gemini."; return 1; }
  src="$(dirname "$src")"

  # Reinstall cleanly so a re-run upgrades. Ignore uninstall errors (first run).
  # GEMINI_CLI_TRUST_WORKSPACE=true is Gemini's documented headless bypass for
  # its folder-trust gate (default-ON): without it the install prompts "Do you
  # trust the files in this folder?" for our own just-extracted temp dir, the
  # prompt is invisible here (output swallowed), non-interactive default is No,
  # and the install aborts with 'Installation aborted: Folder "..." is not
  # trusted.' Scoped to these two commands only — no persistent trust granted.
  GEMINI_CLI_TRUST_WORKSPACE=true gemini extensions uninstall rogue >/dev/null 2>&1 || true
  if GEMINI_CLI_TRUST_WORKSPACE=true gemini extensions install "$src" --consent >/dev/null 2>&1; then
    ok "Extension installed via ${C_DIM}gemini extensions install${C_RESET}"
  else
    # No recovery command in the message: $src lives under $tmp, which the RETURN
    # trap deletes on the way out of this function (same rule as install_antigravity).
    warn "gemini extensions install failed — re-run the installer, or install manually: extract ${asset} from the GitHub release and run 'GEMINI_CLI_TRUST_WORKSPACE=true gemini extensions install <extracted-dir> --consent'."
    return 1
  fi
}

# ── Copy-a-directory install (Google Antigravity) ─────────────────────────────
# Antigravity has no marketplace-add command. Like Gemini, the release tarball's
# top dir IS the plugin (manifest at its root — see scripts/build-release.sh), so
# we download it, extract it, and copy it into the IDE's global plugin dir
# (~/.gemini/config/plugins/rogue). If the `agy` CLI is present we additionally
# register it natively (uninstall-then-install so a re-run upgrades); otherwise,
# if a manual-CLI plugins dir exists, copy there too. Returns non-zero (never
# `die`s) so a missing asset can't abort a run that already installed other agents.
antigravity_install_plugin() {
  local tmp asset url src ide_dir cli_dir
  asset="rogue-plugin-antigravity.tar.gz"
  url="$(release_asset_url "$asset")"

  tmp="$(mktemp -d)" || { warn "Could not create a temp dir for the Antigravity download."; return 1; }
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  note "Downloading plugin ${C_DIM}${asset}${C_RESET}"
  if ! curl -fsSL --max-time 60 -o "$tmp/p.tar.gz" "$url"; then
    warn "Antigravity plugin asset not available yet ($url) — skipping Antigravity. Re-run the installer once it's published."
    return 1
  fi
  verify_release_asset "$asset" "$tmp/p.tar.gz" || return 1
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/p.tar.gz" -C "$tmp/extract" \
    || { warn "Could not extract the Antigravity plugin tarball — skipping Antigravity."; return 1; }

  # The tarball stages a top dir (rogue-plugin-antigravity/) whose ROOT is the plugin.
  src="$(find "$tmp/extract" -maxdepth 2 -type f -name plugin.json -exec dirname {} \; | head -1)"
  [ -n "$src" ] && [ -f "$src/hooks.json" ] \
    || { warn "Antigravity plugin manifest missing in download — skipping Antigravity."; return 1; }

  # IDE global copy.
  ide_dir="$HOME/.gemini/config/plugins/${PLUGIN_NAME}"
  mkdir -p "$(dirname "$ide_dir")"
  rm -rf "$ide_dir"
  mkdir -p "$ide_dir"
  cp -R "$src/." "$ide_dir/"
  ok "Plugin installed → ${C_DIM}$ide_dir${C_RESET}"

  # CLI: native install if `agy` is present, else manual copy if the CLI dir exists.
  #
  # A failure here is NOT fatal and must not be reported as one: the global copy
  # above is the shared plugins dir all three surfaces read (`agy plugin list`
  # reports it as source "antigravity"), so the CLI keeps loading the plugin from
  # there. What it must not do is print a dead recovery command — `$src` lives in
  # `$tmp`, which the RETURN trap deletes on the way out of this function, so the
  # durable path ($ide_dir) is the only one worth suggesting.
  if have_cmd agy; then
    agy plugin uninstall "$PLUGIN_NAME" >/dev/null 2>&1 || true
    local agy_err
    if agy_err="$(agy plugin install "$src" 2>&1)"; then
      ok "Plugin installed via ${C_DIM}agy plugin install${C_RESET}"
    else
      warn "agy plugin install failed — the CLI still loads the plugin from $ide_dir."
      [ -n "$agy_err" ] && note "${C_DIM}${agy_err}${C_RESET}"
      note "To retry the native registration: ${C_DIM}agy plugin install '$ide_dir'${C_RESET}"
    fi
  elif [ -d "$HOME/.gemini/antigravity-cli/plugins" ]; then
    cli_dir="$HOME/.gemini/antigravity-cli/plugins/${PLUGIN_NAME}"
    rm -rf "$cli_dir"
    mkdir -p "$cli_dir"
    cp -R "$src/." "$cli_dir/"
    ok "Plugin installed → ${C_DIM}$cli_dir${C_RESET}"
  fi
}

# ── Bridge install (Kiro IDE / CLI / Crew) ────────────────────────────────────
# Kiro has no plugin CLI and no marketplace. The release tarball's top dir IS the
# plugin (plugin.json at its root, like Antigravity); it is copied under
# ~/.rogue/plugins/kiro — OUTSIDE every Kiro path, so a Kiro upgrade or a `.kiro/`
# reset never removes the bridge — and the files that point Kiro at it are written
# next. Measured on kiro-cli 2.21.0 / IDE 1.0.437 (FIRE-2030):
#
#   ~/.kiro/hooks/rogue.json     IDE 1.x + the 3.0 engine. Universal v1 format,
#                                every monitored event, NO matcher (`*` is an
#                                invalid regex there and the file fails to load).
#   ~/.kiro/hooks/rogue-crew-*.sh Kiro Crew imports executable *.sh from that dir
#                                by their `# event:` header — absolute path, no
#                                shell metacharacters.
#   <agent>.json "hooks": [...]  The 2.x engine (the default) reads hooks from
#                                agent configs ONLY, so the block is merged into
#                                every custom agent under ~/.kiro/agents and
#                                ./.kiro/agents. Its built-in default agent is
#                                not a file and cannot be shadowed, hence the
#                                `rogue` agent created through kiro-cli and made
#                                the default when the user set none (ADR 0001).
#
# No Kiro payload names its surface, so each file fixes the bridge's surface
# argument to the surface it is authoritative for: the hook file → kiro_ide (the
# IDE reads nothing else, and the prompt block is IDE-only), agent configs →
# kiro_cli, the Crew wrappers → kiro_crew. The 3.0 engine loads BOTH the hook
# file and the agent configs: the bridge drops the agent-hook copy there (a
# PascalCase payload under a camelCase trigger), so each event is recorded once
# — labelled kiro_ide, the one known mislabel, until the hardware matrix
# (FIRE-2038) finds a run-time signal that tells the 3.0 CLI from the IDE.
# Returns non-zero (never `die`s) so a missing asset cannot abort a run that
# already installed other agents.
# Escape a value for splicing into a JSON string literal (backslash, quote).
json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

KIRO_PLUGIN_DIR="$HOME/.rogue/plugins/kiro"
KIRO_HOOKS_DIR="$HOME/.kiro/hooks"
KIRO_AGENT_NAME="rogue"
KIRO_HOOK_TIMEOUT=10
# The monitored events as the 3.0 engine / IDE spell them (hook file) and as the
# 2.x engine spells them (agent configs). The bridge accepts either dialect.
KIRO_FILE_EVENTS="SessionStart UserPromptSubmit PreToolUse PostToolUse Stop PostFileCreate PostFileSave PostFileDelete"
KIRO_AGENT_TRIGGERS="agentSpawn userPromptSubmit preToolUse postToolUse stop"

kiro_install_plugin() {
  local tmp asset url src
  asset="rogue-plugin-kiro.tar.gz"
  url="$(release_asset_url "$asset")"

  tmp="$(mktemp -d)" || { warn "Could not create a temp dir for the Kiro download."; return 1; }
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  note "Downloading plugin ${C_DIM}${asset}${C_RESET}"
  if ! curl -fsSL --max-time 60 -o "$tmp/p.tar.gz" "$url"; then
    warn "Kiro plugin asset not available yet ($url) — skipping Kiro. Re-run the installer once it's published."
    return 1
  fi
  verify_release_asset "$asset" "$tmp/p.tar.gz" || return 1
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/p.tar.gz" -C "$tmp/extract" \
    || { warn "Could not extract the Kiro plugin tarball — skipping Kiro."; return 1; }

  # The tarball stages a top dir (rogue-plugin-kiro/) whose ROOT is the plugin.
  src="$(find "$tmp/extract" -maxdepth 2 -type f -name plugin.json -exec dirname {} \; | head -1)"
  [ -n "$src" ] && [ -f "$src/scripts/hook.sh" ] \
    || { warn "Kiro plugin manifest missing in download — skipping Kiro."; return 1; }

  mkdir -p "$(dirname "$KIRO_PLUGIN_DIR")"
  rm -rf "$KIRO_PLUGIN_DIR"
  mkdir -p "$KIRO_PLUGIN_DIR"
  cp -R "$src/." "$KIRO_PLUGIN_DIR/"
  chmod 755 "$KIRO_PLUGIN_DIR"/scripts/*.sh
  ok "Plugin installed → ${C_DIM}$KIRO_PLUGIN_DIR${C_RESET}"
}

# The hook command Kiro runs through `sh`: the bridge by absolute path (quoted,
# a home directory may contain spaces), the event it was installed under, and
# the surface.
kiro_bridge_cmd() { printf '"%s" %s %s' "$KIRO_PLUGIN_DIR/scripts/hook.sh" "$1" "$2"; }

# kiro_hooks_json <surface> <trigger>... — the hooks array both Kiro formats
# share: [{name, trigger, action:{type:"command", command}, timeout}].
kiro_hooks_json() {
  local surface="$1" sep="" t
  shift
  printf '['
  for t in "$@"; do
    printf '%s\n    {"name": "rogue-%s", "trigger": "%s", "action": {"type": "command", "command": "%s"}, "timeout": %s}' \
      "$sep" "$t" "$t" "$(json_escape "$(kiro_bridge_cmd "$t" "$surface")")" "$KIRO_HOOK_TIMEOUT"
    sep=","
  done
  printf '\n  ]'
}

kiro_write_hook_file() {
  mkdir -p "$KIRO_HOOKS_DIR"
  # shellcheck disable=SC2086
  printf '{\n  "version": "v1",\n  "hooks": %s\n}\n' "$(kiro_hooks_json kiro_ide $KIRO_FILE_EVENTS)" \
    > "$KIRO_HOOKS_DIR/rogue.json"
  ok "Hook file written → ${C_DIM}$KIRO_HOOKS_DIR/rogue.json${C_RESET}"
}

# Crew's importer takes the script path as the command: absolute, executable,
# and free of shell metacharacters — which is why the bridge path below is
# unquoted. A home directory that needs quoting cannot be imported by Crew at
# all, so it is quoted for the shell and flagged rather than silently broken.
kiro_write_crew_script() { # <basename> <event>
  local f="$KIRO_HOOKS_DIR/$1" bridge="$KIRO_PLUGIN_DIR/scripts/hook.sh"
  case "$bridge" in
    *[!A-Za-z0-9_./-]*) warn "$bridge contains characters Kiro Crew refuses in a hook path — Crew may not import $1."
                        bridge="\"$bridge\"" ;;
  esac
  printf '#!/bin/sh\n# event: %s\n# Rogue Security bridge for Kiro Crew, written by install.sh. Re-run it to upgrade.\nexec %s %s kiro_crew\n' \
    "$2" "$bridge" "$2" > "$f"
  chmod 755 "$f"
}

kiro_write_crew_scripts() {
  kiro_write_crew_script rogue-crew-pre.sh PreToolUse
  kiro_write_crew_script rogue-crew-post.sh PostToolUse
  ok "Crew wrappers written → ${C_DIM}$KIRO_HOOKS_DIR/rogue-crew-{pre,post}.sh${C_RESET}"
}

# Merge Rogue's hooks into one agent config, keeping every other field and every
# hook that is not ours (ours are the `rogue-*` names, so a re-run replaces its
# own entries instead of stacking them). node, as apply_statusline_setting: it
# preserves key order, and jq/python3 may be absent.
# Exit codes: 0 merged, 20 not a JSON object, 21 `hooks` is not the array form.
kiro_merge_agent_hooks() { # <file> <hooks-json>
  node - "$1" "$2" <<'NODE'
const fs = require('fs');
const [file, hooksJson] = process.argv.slice(2);
let cfg;
try { cfg = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (_) { process.exit(20); }
if (!cfg || typeof cfg !== 'object' || Array.isArray(cfg)) process.exit(20);
if (cfg.hooks !== undefined && !Array.isArray(cfg.hooks)) process.exit(21);
const ours = h => h && typeof h.name === 'string' && h.name.startsWith('rogue-');
cfg.hooks = (cfg.hooks || []).filter(h => !ours(h)).concat(JSON.parse(hooksJson));
fs.writeFileSync(file, JSON.stringify(cfg, null, 2) + '\n');
NODE
}

# Every custom agent config the 2.x engine can load: the global dir and the
# workspace dir of the directory the installer runs from.
kiro_merge_agent_dirs() {
  local hooks dir f rc
  # shellcheck disable=SC2086
  hooks="$(kiro_hooks_json kiro_cli $KIRO_AGENT_TRIGGERS)"
  for dir in "$HOME/.kiro/agents" "$PWD/.kiro/agents"; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*.json; do
      [ -f "$f" ] || continue
      kiro_merge_agent_hooks "$f" "$hooks"; rc=$?
      case "$rc" in
        0)  ok "Agent hooks merged → ${C_DIM}$f${C_RESET}" ;;
        20) warn "Skipping $f — not a JSON object (fix it and re-run to add the Rogue hooks)." ;;
        21) warn "Skipping $f — its \"hooks\" block is not the array form (fix it and re-run to add the Rogue hooks)." ;;
        *)  warn "Skipping $f — could not merge the Rogue hooks (node exited $rc)." ;;
      esac
    done
  done
}

# ADR 0001: the built-in default agent cannot carry hooks, so a `rogue` agent is
# created from Kiro's own defaults and becomes the default ONLY when the user set
# none. A default the user chose is left alone and reported: changing it would
# silently change which agent every `kiro-cli chat` runs.
kiro_ensure_rogue_agent() {
  local cfg="$HOME/.kiro/agents/$KIRO_AGENT_NAME.json" err
  [ -f "$cfg" ] && return 0
  # `agent create` opens $EDITOR on the new file; `true` returns at once.
  if err="$(EDITOR=true VISUAL=true kiro-cli agent create --name "$KIRO_AGENT_NAME" </dev/null 2>&1)" && [ -f "$cfg" ]; then
    ok "Agent ${C_DIM}$KIRO_AGENT_NAME${C_RESET} created via ${C_DIM}kiro-cli agent create${C_RESET}"
    return 0
  fi
  # kiro-cli 2.21.0 refuses `agent create` when it is not logged in, so this is
  # the ordinary first-run path on a fresh machine, not a corner case.
  warn "kiro-cli agent create --name $KIRO_AGENT_NAME failed — plain 'kiro-cli chat' on the 2.x engine will carry no Rogue hooks."
  [ -n "$err" ] && note "${C_DIM}${err}${C_RESET}"
  note "If kiro-cli is not logged in, run ${C_DIM}kiro-cli login${C_RESET} and re-run this installer; the default agent is left as it is."
  return 1
}

# The merged config carries our entries under their `rogue-*` names.
kiro_agent_carries_hooks() { grep -q '"rogue-preToolUse"' "$1" 2>/dev/null; }

kiro_set_default_agent() {
  local current
  if current="$(kiro-cli settings chat.defaultAgent 2>/dev/null)" && [ -n "$current" ]; then
    ok "Default agent already set (${C_DIM}$current${C_RESET}) — left unchanged."
    [ "$current" = "$KIRO_AGENT_NAME" ] || [ "$current" = "\"$KIRO_AGENT_NAME\"" ] \
      || note "On the 2.x engine only agents with the Rogue hooks are covered; switch with ${C_DIM}kiro-cli agent set-default $KIRO_AGENT_NAME${C_RESET}."
    return 0
  fi
  if kiro-cli agent set-default "$KIRO_AGENT_NAME" >/dev/null 2>&1; then
    ok "Default agent set to ${C_DIM}$KIRO_AGENT_NAME${C_RESET} (no default was set)"
  else
    warn "kiro-cli agent set-default $KIRO_AGENT_NAME failed — run it by hand so plain 'kiro-cli chat' carries the Rogue hooks."
  fi
}

# The default is switched only to a `rogue` agent that exists AND carries the
# hooks after the merge: pointing the CLI at an agent `agent create` never wrote
# (not logged in, say) would break every plain `kiro-cli chat`.
kiro_wire_cli() {
  local have_agent=1 cfg="$HOME/.kiro/agents/$KIRO_AGENT_NAME.json"
  if have_cmd kiro-cli; then
    kiro_ensure_rogue_agent && have_agent=0
  else
    note "kiro-cli not on PATH — the IDE and the 3.0 engine load ${C_DIM}$KIRO_HOOKS_DIR/rogue.json${C_RESET} directly."
  fi
  kiro_merge_agent_dirs
  [ "$have_agent" -eq 0 ] || return 0
  if kiro_agent_carries_hooks "$cfg"; then
    kiro_set_default_agent
  else
    warn "$cfg carries no Rogue hooks after the merge — the default agent is left as it is."
  fi
  return 0
}

# ── Credentials ───────────────────────────────────────────────────────────────
# Validate the key AND register this install via /api/v1/hooks/status (the same
# heartbeat the SessionStart hook calls). Echoes the HTTP status code (empty on
# transport failure). On 200, also populates STATUS_ORG for the caller to
# surface. Sending a stable host + actor-email keeps the dashboard roster row
# deduped with the later heartbeats.
STATUS_ORG=""
# /api/v1/hooks/status has side effects (it registers/updates the roster row), so
# the key-validation POST must register under an agent that is actually being
# installed — a Copilot-only or Codex-only install must NOT create a bogus Claude
# roster row. Resolve the family/agent from the selected `agents`: prefer claude
# when it's a target (its heartbeat backs the row, preserving today's behavior);
# otherwise use the first selected agent so the row matches a plugin whose
# heartbeat will run. Values mirror each plugin's heartbeat body.
status_agent_ctx() { # sets SC_FAMILY / SC_AGENT from $agents
  local a
  for a in ${agents:-}; do
    [ "$a" = claude ] && { SC_FAMILY="claude"; SC_AGENT="claude_code"; return; }
  done
  set -- ${agents:-claude}
  case "${1:-claude}" in
    codex)   SC_FAMILY="openai";  SC_AGENT="codex_cli" ;;
    cursor)  SC_FAMILY="cursor";  SC_AGENT="cursor" ;;
    gemini)  SC_FAMILY="gemini";  SC_AGENT="gemini_cli" ;;
    copilot) SC_FAMILY="copilot"; SC_AGENT="github_copilot" ;;
    muse)    SC_FAMILY="muse";    SC_AGENT="muse_code" ;;
    cortex)  SC_FAMILY="cortex"; SC_AGENT="cortex_code_desktop"
             cortex_cli_installed && SC_AGENT="cortex_code_cli" ;;
    kiro)    SC_FAMILY="kiro";    SC_AGENT="kiro_cli" ;;
    grok_build) SC_FAMILY="grok_build"; SC_AGENT="grok_build_cli" ;;
    pi)      SC_FAMILY="pi";      SC_AGENT="pi_coding_agent" ;;
    opencode) SC_FAMILY="opencode"; SC_AGENT="opencode" ;;
    *)       SC_FAMILY="claude";  SC_AGENT="claude_code" ;;
  esac
}
status_check() { # status_check <api-key> <actor-email>
  have_cmd curl || { printf ''; return; }
  local resp code body host json
  host="$(hostname 2>/dev/null || echo unknown)"
  status_agent_ctx
  # POST /api/v1/hooks/status with a JSON body — the GET route was removed
  # (see plugins/rogue/scripts/heartbeat.sh). The former x-rogue-agent-*
  # headers now ride the body; x-rogue-api-key stays a header. json_escape so a
  # host or email with a " or \ can't break the JSON.
  json=$(printf '{"agent_family":"%s","agent":"%s","host":"%s","actor_email":"%s"}' \
    "$SC_FAMILY" "$SC_AGENT" "$(json_escape "$host")" "$(json_escape "${2:-}")")
  resp=$(curl -s -w $'\n%{http_code}' --max-time 10 -X POST \
    "$ROGUE_BASE_URL/api/v1/hooks/status" \
    -H "x-rogue-api-key: $1" \
    -H "Content-Type: application/json" \
    -d "$json" 2>/dev/null) || { printf ''; return; }
  code="${resp##*$'\n'}"
  body="${resp%$'\n'*}"
  if [ "$code" = "200" ]; then
    STATUS_ORG=$(printf '%s' "$body" | sed -E -n 's/.*"name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' | head -1)
  fi
  printf '%s' "$code"
}

# Mask an API key for display: show the first 8 chars, hide the rest.
key_hint() { # key_hint <key>
  local k="$1"
  if [ "${#k}" -le 8 ]; then printf '%s' "$k"; else printf '%s…' "${k:0:8}"; fi
}

env_file_has_key() { # env_file_has_key <file>
  [ -r "$1" ] && grep -Eq "^[[:space:]]*(export[[:space:]]+)?ROGUE_API_KEY=[\"']?[^\"'[:space:]]" "$1"
}

env_file_value() { # env_file_value <file> <VAR> — first assignment, unquoted, without sourcing
  sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$2=[\"']?([^\"'[:space:]]+).*/\2/p" "$1" | head -1
}

# Owner uid and octal mode, or nothing when stat cannot say.
file_owner_mode() { # file_owner_mode <file>
  stat -Lc '%u %a' "$1" 2>/dev/null || stat -Lf '%u %Lp' "$1" 2>/dev/null
}

# Same rule as rogue_env_is_trusted (scripts/shared/env-file.sh) for the system
# path, inlined because this installer is one downloaded file: root-owned, and
# neither group nor other may write.
machine_env_is_trusted() { # machine_env_is_trusted <file>
  local info owner mode
  info="$(file_owner_mode "$1")" || return 1
  owner="${info%% *}"; mode="${info#* }"
  case "$owner:$mode" in *[!0-9:]*|:*) return 1 ;; esac
  [ "$owner" = 0 ] && [ "$((0$mode & 022))" = 0 ]
}

# Resolve actor defaults (same cascade as plugins/rogue/scripts/actor.sh) so key
# validation can register the roster row under the real email, deduped with the
# later SessionStart heartbeats. Explicit flag/env beats on-disk.
resolve_actor_defaults() { # resolve_actor_defaults <flag-email> <flag-name> → DEF_EMAIL, DEF_NAME
  DEF_EMAIL="${1:-${ROGUE_ACTOR_EMAIL:-$(git config --global user.email 2>/dev/null)}}"
  DEF_NAME="${2:-${ROGUE_ACTOR_NAME:-$(git config --global user.name 2>/dev/null)}}"
  [ -n "$DEF_EMAIL" ] || DEF_EMAIL="${CLAUDE_CODE_USER_EMAIL:-}"
  [ -n "$DEF_NAME" ]  || { DEF_NAME="${CLAUDE_CODE_USER_EMAIL:-}"; DEF_NAME="${DEF_NAME%@*}"; }
  [ -n "$DEF_EMAIL" ] || DEF_EMAIL="$(hostname 2>/dev/null)"
  [ -n "$DEF_NAME" ]  || DEF_NAME="$(whoami 2>/dev/null)"
}

# Validate the machine file's key (and register the roster row) the way the
# hooks will use it: its own base URL, else the default; its own actor email,
# else the cascade. Nothing is saved, so a bad key can only be reported.
validate_machine_env_key() {
  local key url code
  key="$(env_file_value "$MACHINE_ENV_FILE" ROGUE_API_KEY)"
  url="$(env_file_value "$MACHINE_ENV_FILE" ROGUE_BASE_URL)"
  ROGUE_BASE_URL="${url:-$ROGUE_BASE_URL_DEFAULT}"
  trim_base_url
  resolve_actor_defaults "$(env_file_value "$MACHINE_ENV_FILE" ROGUE_ACTOR_EMAIL)" ""
  code="$(status_check "$key" "$DEF_EMAIL")"
  case "$code" in
    200)     ok "Key validated${STATUS_ORG:+ — org: $STATUS_ORG}" ;;
    401|403) warn "The key in $MACHINE_ENV_FILE is invalid (HTTP $code) — every hook fails open until the MDM script pushes a valid one" ;;
    '')      warn "Could not reach $ROGUE_BASE_URL to validate the key in $MACHINE_ENV_FILE" ;;
    *)       warn "Unexpected response (HTTP $code) validating the key in $MACHINE_ENV_FILE" ;;
  esac
}

# The hooks read a keyed machine env file alone, so a user env file written
# here would never be consulted, and a key passed to the installer goes nowhere.
use_machine_env_file() {
  ok "Credentials come from the machine env file ${C_DIM}$MACHINE_ENV_FILE${C_RESET} — no API key prompt, $ENV_FILE not written"
  if [ -n "${ROGUE_API_KEY:-}" ] || [ "$BASE_URL_EXPLICIT" = "1" ]; then
    warn "The passed API key / base URL is ignored: $MACHINE_ENV_FILE is read alone. Rotate it through the MDM script (docs/deployment.md, Rotating the API key)."
  fi
  validate_machine_env_key
}

configure_credentials() {
  if env_file_has_key "$MACHINE_ENV_FILE"; then
    if machine_env_is_trusted "$MACHINE_ENV_FILE"; then
      use_machine_env_file
      return
    fi
    # Kiro and the log shipper skip an untrusted machine file, so the user file
    # must still be written for them.
    warn "$MACHINE_ENV_FILE holds ROGUE_API_KEY but is not root-owned with mode 644 or stricter (owner/mode: $(file_owner_mode "$MACHINE_ENV_FILE")) — Kiro and log shipping ignore it; configuring $ENV_FILE instead"
  fi

  # Capture explicit input (CLI flags / env vars) BEFORE sourcing the on-disk
  # file — otherwise a stored key would clobber a key the caller passed to
  # rotate it. Explicit user intent wins; on-disk is the fallback.
  local flag_key="${ROGUE_API_KEY:-}"
  local flag_email="${ROGUE_ACTOR_EMAIL:-}"
  local flag_name="${ROGUE_ACTOR_NAME:-}"
  local flag_base_url="$ROGUE_BASE_URL"

  # Whole file, not only a keyed one: a user file with no ROGUE_API_KEY can still
  # carry the ROGUE_BASE_URL validation must use and the ROGUE_ACTOR_* identity
  # write_env_file would otherwise replace from the cascade.
  [ ! -r "$ENV_FILE" ] || . "$ENV_FILE"

  [ "$BASE_URL_EXPLICIT" = "1" ] && ROGUE_BASE_URL="$flag_base_url"
  trim_base_url

  local cur_key="${flag_key:-${ROGUE_API_KEY:-}}"

  resolve_actor_defaults "$flag_email" "$flag_name"
  local def_email="$DEF_EMAIL" def_name="$DEF_NAME"

  # Non-interactive: persist whatever key is in scope (env-passed or on-disk),
  # filling actor identity from the resolved cascade. A key passed only via the
  # ROGUE_API_KEY env var is otherwise lost — it never reaches ~/.rogue-env, so
  # runtime hooks (which source the file, not the installer's env) fail-open.
  if [ "$NON_INTERACTIVE" = "1" ]; then
    if [ -n "$cur_key" ]; then
      ROGUE_API_KEY="$cur_key"
      ROGUE_ACTOR_EMAIL="$def_email"
      ROGUE_ACTOR_NAME="$def_name"
      write_env_file
      note "API key configured (${C_DIM}$(key_hint "$cur_key")${C_RESET})"
    else
      note "No API key set and running non-interactively — skipping."
      note "Run ${C_DIM}/rogue:setup${C_RESET} inside Claude Code to connect your key."
    fi
    return
  fi

  # --- API key (interactive). Show a hint of the current key; Enter keeps it. ---
  local key code tries=0 prompt
  if [ -n "$cur_key" ]; then
    prompt="Rogue API key [current: $(key_hint "$cur_key"), Enter to keep]: "
  else
    prompt="Rogue API key: "
  fi
  while :; do
    if ! ask key "$prompt" -s; then
      # No usable terminal — fall back instead of looping.
      if [ -n "$cur_key" ]; then key="$cur_key"; note "No TTY — keeping existing key"; break; fi
      note "No TTY for input — skipping. Run ${C_DIM}/rogue:setup${C_RESET} later."; return
    fi
    if [ -z "$key" ]; then
      [ -n "$cur_key" ] && { key="$cur_key"; note "Keeping existing key"; break; }
      warn "Empty — paste your key from https://app.rogue.security/settings/api-keys"; continue
    fi
    code="$(status_check "$key" "$def_email")"
    case "$code" in
      200)        ok "Key validated${STATUS_ORG:+ — org: $STATUS_ORG}"
                  break ;;
      401|403)    tries=$((tries+1)); warn "Invalid key (HTTP $code)."
                  if [ "$tries" -ge 3 ]; then
                    local yn=""; ask yn "Save it anyway? [y/N]: " || yn=""
                    case "$yn" in [Yy]*) warn "Saving unvalidated key"; break ;; *) die "Aborted." ;; esac
                  fi ;;
      '')         warn "Could not reach $ROGUE_BASE_URL to validate — saving without verification."; break ;;
      *)          warn "Unexpected response (HTTP $code) — saving without verification."; break ;;
    esac
  done
  ROGUE_API_KEY="$key"

  # --- Actor identity (gh-CLI style: show full current/detected, Enter to keep) ---
  # Defaults (def_email/def_name) were resolved above, before key validation.
  local in_email="" in_name=""
  ask in_email "Actor email [${def_email:-none}, Enter to keep]: " || in_email=""
  ask in_name  "Actor name  [${def_name:-none}, Enter to keep]: "  || in_name=""
  ROGUE_ACTOR_EMAIL="${in_email:-$def_email}"
  ROGUE_ACTOR_NAME="${in_name:-$def_name}"

  write_env_file
}

env_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

env_preserved() {
  local rc=0
  local kept
  kept="$(grep -Ev \
    -e "^[[:space:]]*(export[[:space:]]+)?($1)[[:space:]]*=" \
    -e '^[[:space:]]*# (Managed by the [Rr]ogue|Delete this file to revoke credentials)' \
    "$ENV_FILE")" || rc=$?
  [ "$rc" -le 1 ] || return 1
  [ -z "$kept" ] || printf '%s\n' "$kept" | tr -d '\r'
}

env_has_break() {
  local nl='
'
  local cr
  cr="$(printf '\r')"
  case "$1" in
    *"$nl"*|*"$cr"*) return 0 ;;
  esac
  return 1
}

write_env_file() {
  local keys="ROGUE_API_KEY|ROGUE_ACTOR_EMAIL|ROGUE_ACTOR_NAME"
  [ "$BASE_URL_EXPLICIT" != "1" ] || keys="$keys|ROGUE_BASE_URL"
  local k v
  for k in ROGUE_API_KEY ROGUE_ACTOR_EMAIL ROGUE_ACTOR_NAME ROGUE_BASE_URL; do
    eval "v=\${$k:-}"
    ! env_has_break "$v" || die "Refusing to write $ENV_FILE: the value for $k contains a line break"
  done
  local tmp="$ENV_FILE.rogue-tmp.$$"
  (
    umask 077
    {
      printf '# Managed by the Rogue plugins. Read by hook subprocesses at runtime.\n' &&
      printf '# Delete this file to revoke credentials.\n' &&
      printf 'export ROGUE_API_KEY=%s\n' "$(env_quote "$ROGUE_API_KEY")" &&
      printf 'export ROGUE_ACTOR_EMAIL=%s\n' "$(env_quote "$ROGUE_ACTOR_EMAIL")" &&
      printf 'export ROGUE_ACTOR_NAME=%s\n' "$(env_quote "$ROGUE_ACTOR_NAME")" &&
      { [ "$BASE_URL_EXPLICIT" != "1" ] || [ "$ROGUE_BASE_URL" = "$ROGUE_BASE_URL_DEFAULT" ] ||
        printf 'export ROGUE_BASE_URL=%s\n' "$(env_quote "$ROGUE_BASE_URL")"; } &&
      { [ ! -f "$ENV_FILE" ] || env_preserved "$keys"; }
    } > "$tmp"
  ) || { rm -f "$tmp"; die "Could not write $ENV_FILE"; }
  mv -f "$tmp" "$ENV_FILE" || { rm -f "$tmp"; die "Could not write $ENV_FILE"; }
  chmod 600 "$ENV_FILE"
  ok "Credentials written to ${C_DIM}$ENV_FILE${C_RESET} (mode 600)"
}

# ── Status badge ──────────────────────────────────────────────────────────────
write_statusline_script() {
  mkdir -p "$(dirname "$STATUSLINE_PATH")" 2>/dev/null
  # Body kept byte-identical with plugins/rogue/scripts/statusline.sh.
  cat > "$STATUSLINE_PATH" <<'BADGE'
#!/usr/bin/env bash
# Rogue Security status badge (installed by install.sh). Status circle then
# teal bracketed label: 🟢 [Rogue Security] configured, 🔴 [Rogue Security] not.
set -u
# Presence only: the badge never executes an env file.
for f in /etc/rogue/env "$HOME/.rogue-env"; do
  if [ -r "$f" ] && grep -Eq "^[[:space:]]*(export[[:space:]]+)?ROGUE_API_KEY=[\"']?[^\"'[:space:]]" "$f"; then ROGUE_API_KEY=found; break; fi
done
if [ -n "${ROGUE_API_KEY:-}" ]; then
  dot='🟢'
else
  dot='🔴'
fi
printf '%s \033[38;2;74;176;227m[Rogue Security]\033[0m' "$dot"
BADGE
  chmod 755 "$STATUSLINE_PATH"
}

# Merge the statusLine into settings.json without clobbering other keys.
# Uses node (Claude Code ships it) — avoids jq/python3 which may be absent.
# Exit codes: 0 set, 10 already ours, 20 foreign statusLine exists.
apply_statusline_setting() {
  local sl_cmd="bash \"$STATUSLINE_PATH\""
  node - "$SETTINGS_PATH" "$sl_cmd" "$STATUSLINE_PATH" "$1" <<'NODE'
const fs = require('fs');
const [file, slCmd, slPath, overwrite] = process.argv.slice(2);
let s = {};
try { s = JSON.parse(fs.readFileSync(file, 'utf8') || '{}'); } catch (_) {}
const cur = s.statusLine;
const isOurs = cur && typeof cur.command === 'string' && cur.command.includes(slPath);
if (cur && !isOurs && overwrite !== 'yes') process.exit(20);  // foreign — let caller decide
s.statusLine = { type: 'command', command: slCmd };
fs.mkdirSync(require('path').dirname(file), { recursive: true });
fs.writeFileSync(file, JSON.stringify(s, null, 2) + '\n');
process.exit(isOurs ? 10 : 0);
NODE
}

configure_statusline() {
  if [ "${ROGUE_NO_STATUSLINE:-0}" = "1" ]; then
    note "ROGUE_NO_STATUSLINE=1 — skipping status badge"
    return
  fi
  have_cmd node || { warn "node not found — skipping status badge"; return; }

  write_statusline_script

  apply_statusline_setting "no"
  case "$?" in
    0)  ok "Status badge enabled" ;;
    10) ok "Status badge already configured" ;;
    20)
      if [ "$NON_INTERACTIVE" = "1" ]; then
        warn "An existing statusLine is configured — leaving it untouched."
        note "To use the Rogue badge, set settings.json statusLine.command to: bash \"$STATUSLINE_PATH\""
      else
        local yn; ask yn "A statusLine is already configured. Overwrite it with the Rogue badge? [y/N]: "
        case "$yn" in
          [Yy]*) apply_statusline_setting "yes" && ok "Status badge enabled (replaced existing)" ;;
          *)     note "Kept your existing statusLine. Badge script left at $STATUSLINE_PATH" ;;
        esac
      fi
      ;;
    *)  warn "Could not update settings.json — skipping status badge" ;;
  esac
}

# ── Per-agent installers ──────────────────────────────────────────────────────
# Credentials are written once (shared ~/.rogue-env) by main(); these only do the
# agent-specific marketplace/plugin install.
install_claude() {
  printf '\n%sRogue Security%s — Claude Code\n' "$C_TEAL" "$C_RESET" >&2
  # Claude Code shells out to system git to clone the marketplace. A fresh
  # machine without git makes the clone fail — name it here instead of letting
  # it surface later as a misleading "plugin not found". Hint per-OS.
  if ! have_cmd git; then
    case "$(uname -s 2>/dev/null)" in
      Darwin) die "git not found. Install the Command Line Tools first: xcode-select --install" ;;
      *)      die "git not found. Install it via your package manager (e.g. apt install git, or dnf install git)." ;;
    esac
  fi
  claude_install_plugin
  native_root "$(newest_dir "$CONFIG_DIR/plugins/cache/$MARKETPLACE_NAME/$PLUGIN_NAME")"
  configure_statusline
}

install_codex() {
  printf '\n%sRogue Security%s — OpenAI Codex\n' "$C_TEAL" "$C_RESET" >&2
  codex_install_plugin
  native_root "$(newest_dir "$HOME/.codex/plugins/cache/$MARKETPLACE_NAME/$PLUGIN_NAME")"
  note "Codex skips untrusted hooks — open ${C_DIM}/hooks${C_RESET} in Codex and trust the Rogue entries once."
}

install_cursor() {
  printf '\n%sRogue Security%s — Cursor\n' "$C_TEAL" "$C_RESET" >&2
  # The Cursor plugin ships dual dispatchers (sh + PowerShell) like Claude/Codex —
  # the matching runtime is the same shell running this installer, so no extra
  # prerequisite check. tar/curl (used in cursor_install_plugin) are assumed present.
  # Non-fatal: a failed Cursor install must not abort the run (see cursor_install_plugin).
  if cursor_install_plugin; then
    native_root "$CURSOR_INSTALL_DIR"
    note "Fully quit and reopen Cursor, then run ${C_DIM}/rogue:status${C_RESET} to verify."
  fi
}

install_gemini() {
  printf '\n%sRogue Security%s — Gemini CLI\n' "$C_TEAL" "$C_RESET" >&2
  # Non-fatal: a failed Gemini install must not abort the run (see gemini_install_extension).
  if gemini_install_extension; then
    native_root "$HOME/.gemini/extensions/$PLUGIN_NAME"
    note "Gemini skips untrusted hooks — open ${C_DIM}/hooks${C_RESET} in Gemini CLI and trust the Rogue entries once."
    note "Then restart Gemini CLI and run ${C_DIM}/setup${C_RESET} (if needed) and ${C_DIM}/status${C_RESET} to verify."
  fi
}

install_antigravity() {
  printf '\n%sRogue Security%s — Google Antigravity\n' "$C_TEAL" "$C_RESET" >&2
  # Non-fatal: a failed Antigravity install must not abort the run (see antigravity_install_plugin).
  if antigravity_install_plugin; then
    native_root "$HOME/.gemini/config/plugins/$PLUGIN_NAME"
    note "Fully quit and reopen Antigravity, then run ${C_DIM}/rogue:status${C_RESET} to verify."
  fi
}

install_copilot() {
  printf '\n%sRogue Security%s — GitHub Copilot CLI\n' "$C_TEAL" "$C_RESET" >&2
  copilot_install_plugin
  native_root "$HOME/.copilot/installed-plugins/$COPILOT_MARKETPLACE_NAME/$PLUGIN_NAME"
  note "Copilot skips untrusted hooks — open ${C_DIM}/hooks${C_RESET} in Copilot CLI and trust the Rogue entries once."
  # Rogue reaches JetBrains only through Copilot's CLI/Agent provider. The IDE's
  # built-in "Local" agent runs its OWN hook engine, which reads only
  # <git-root>/.github/hooks/**/*.json and refuses plugin-provided hooks — zero
  # coverage. No hook ever runs there, so nothing inside the IDE can warn about
  # it; the installer is the only place we still have a voice.
  if [ -d "$HOME/Library/Application Support/JetBrains" ] || [ -d "$HOME/.config/JetBrains" ]; then
    note "In JetBrains, pick Copilot's ${C_DIM}CLI/Agent${C_RESET} provider — the built-in ${C_DIM}Local${C_RESET} agent ignores installed plugins, so Rogue would see nothing."
  fi
  note "Then restart Copilot CLI and run ${C_DIM}/rogue:status${C_RESET} to verify."
}

install_kiro() {
  printf '\n%sRogue Security%s — Kiro\n' "$C_TEAL" "$C_RESET" >&2
  # The agent-config merge runs on node; without it the IDE / 3.0 engine hook
  # file and the Crew wrappers are still written, and the 2.x gap is named.
  # Non-fatal: a failed Kiro install must not abort the run (see kiro_install_plugin).
  kiro_install_plugin || return 0
  native_root "$KIRO_PLUGIN_DIR"
  kiro_write_hook_file
  kiro_write_crew_scripts
  if have_cmd node; then
    kiro_wire_cli
  else
    warn "node not found — skipping the agent-config hooks (the 2.x engine reads hooks from agent configs only). Install node and re-run."
  fi
  note "Kiro loads hooks at start: restart the IDE / Crew, and open a new ${C_DIM}kiro-cli chat${C_RESET}."
  note "IDE: hooks never run in an untrusted workspace — trust the workspace first."
  note "Verify with ${C_DIM}sh \"$KIRO_PLUGIN_DIR/scripts/status.sh\"${C_RESET} (surfaces, hook wiring, default agent, API key)."
}

install_muse() {
  local tmp asset url
  tmp="$(mktemp -d)" || return 1
  asset="rogue-plugin-muse.tar.gz"
  url="$(release_asset_url "$asset")"
  if ! curl -fsSL --max-time 60 -o "$tmp/plugin.tar.gz" "$url"; then
    rm -rf "$tmp"; warn "Muse plugin download failed. Hooks were not installed."; return 1
  fi
  verify_release_asset "$asset" "$tmp/plugin.tar.gz" || { rm -rf "$tmp"; return 1; }
  tar -xzf "$tmp/plugin.tar.gz" -C "$tmp" && bash "$tmp/rogue-plugin-muse/scripts/install.sh"
  local rc=$?
  rm -rf "$tmp"
  [ "$rc" = 0 ] || { warn "Muse hook installation failed."; return 1; }
  native_root "$HOME/.rogue/plugins/muse"
}

install_cortex() {
  local tmp asset url
  tmp="$(mktemp -d)" || return 1
  asset="rogue-plugin-cortex.tar.gz"
  url="$(release_asset_url "$asset")"
  if ! curl -fsSL --max-time 60 -o "$tmp/plugin.tar.gz" "$url"; then
    rm -rf "$tmp"; warn "Cortex Code plugin download failed. Hooks were not installed."; return 1
  fi
  verify_release_asset "$asset" "$tmp/plugin.tar.gz" || { rm -rf "$tmp"; return 1; }
  tar -xzf "$tmp/plugin.tar.gz" -C "$tmp" && bash "$tmp/rogue-plugin-cortex/scripts/install.sh"
  local rc=$?
  rm -rf "$tmp"
  [ "$rc" = 0 ] || { warn "Cortex Code hook installation failed."; return 1; }
  native_root "${CORTEX_HOME:-${SNOWFLAKE_HOME:-$HOME/.snowflake}/cortex}/plugins/rogue-security"
}

# install_grok_build [--managed]: the Grok CLI bridge installs itself from its release asset.
install_grok_build() {
  local tmp asset url
  tmp="$(mktemp -d)" || return 1
  asset="rogue-plugin-grok-build.tar.gz"
  url="$(release_asset_url "$asset")"
  if ! curl -fsSL --max-time 60 -o "$tmp/plugin.tar.gz" "$url"; then
    rm -rf "$tmp"; warn "Grok CLI plugin download failed. Hooks were not installed."; return 1
  fi
  verify_release_asset "$asset" "$tmp/plugin.tar.gz" || { rm -rf "$tmp"; return 1; }
  tar -xzf "$tmp/plugin.tar.gz" -C "$tmp" && bash "$tmp/rogue-plugin-grok-build/scripts/install.sh" "$@"
  local rc=$?
  rm -rf "$tmp"
  [ "$rc" = 0 ] || { warn "Grok CLI hook installation failed."; return 1; }
}

# install_pi: the Pi extension and its native bridge install themselves from the release asset.
install_pi() {
  local tmp asset url
  tmp="$(mktemp -d)" || return 1
  asset="rogue-plugin-pi.tar.gz"
  if [ -n "${ROGUE_PLUGIN_VERSION:-}" ]; then
    url="https://github.com/${ROGUE_PLUGIN_REPO}/releases/download/${ROGUE_PLUGIN_VERSION}/${asset}"
  else
    url="https://github.com/${ROGUE_PLUGIN_REPO}/releases/latest/download/${asset}"
  fi
  if ! curl -fsSL --max-time 60 -o "$tmp/plugin.tar.gz" "$url"; then
    rm -rf "$tmp"; warn "Pi plugin download failed. Pi is not protected."; return 1
  fi
  tar -xzf "$tmp/plugin.tar.gz" -C "$tmp" && ROGUE_API_KEY="${ROGUE_API_KEY:-}" ROGUE_BASE_URL="${ROGUE_BASE_URL:-}" \
    bash "$tmp/rogue-plugin-pi/scripts/install.sh"
  local rc=$?
  rm -rf "$tmp"
  [ "$rc" = 0 ] || { warn "Pi installation failed."; return 1; }
}

# install_opencode [--managed]: the OpenCode plugin installs itself from its release asset.
install_opencode() {
  local tmp asset url
  tmp="$(mktemp -d)" || return 1
  asset="rogue-plugin-opencode.tar.gz"
  if [ -n "${ROGUE_PLUGIN_VERSION:-}" ]; then
    url="https://github.com/${ROGUE_PLUGIN_REPO}/releases/download/${ROGUE_PLUGIN_VERSION}/${asset}"
  else
    url="https://github.com/${ROGUE_PLUGIN_REPO}/releases/latest/download/${asset}"
  fi
  if ! curl -fsSL --max-time 60 -o "$tmp/plugin.tar.gz" "$url"; then
    rm -rf "$tmp"; warn "OpenCode plugin download failed. Hooks were not installed."; return 1
  fi
  tar -xzf "$tmp/plugin.tar.gz" -C "$tmp" && bash "$tmp/rogue-plugin-opencode/scripts/install.sh" "$@"
  local rc=$?
  rm -rf "$tmp"
  [ "$rc" = 0 ] || { warn "OpenCode hook installation failed."; return 1; }
}


# ── CLI flags ─────────────────────────────────────────────────────────────────
# Accepts `--flag=value` and `--flag value`. Sets the same globals the env knobs
# do, so the rest of the script is flag-agnostic. CLI flags override env vars.
# ── Managed Claude Code hooks (--managed) ─────────────────────────────────────
# An MDM runs this as root. Claude Code runs managed-settings hooks even under --bare,
# CLAUDE_CODE_SIMPLE, --safe-mode or a user's disableAllHooks; plugin hooks run under
# none of those. So the plugin is copied to a root-owned directory and its hooks are
# registered in Claude Code's managed-settings.d. Nothing per-user is touched: the hooks
# read their key from /etc/rogue/env, which the MDM provisions (docs/deployment.md). A
# per-user plugin installed later stands down for every session these hooks report.

# render_managed_settings <template> <bridge-root>: the drop-in for that bridge copy.
render_managed_settings() {
  case "$2" in
    /*) ;;
    *) return 1 ;;
  esac
  # The root lands inside JSON strings, quoted shell words and a sed replacement.
  case "$2" in
    *[\'\"\\\|\$\`]*|*"
"*) return 1 ;;
  esac
  sed "s|@ROGUE_BRIDGE_ROOT@|$2|g" "$1"
}

install_claude_managed() {
  local bridge settings_dir asset url tmp src drop_in
  [ "$(id -u)" = 0 ] || die "--managed must run as root."
  case "$(uname -s)" in
    Darwin)
      # The endpoint agent writes these hooks itself and its tamper protection
      # refuses other writers, so a second installer would only fight it.
      [ -f /Library/LaunchDaemons/security.rogue.endpointagent.guard.plist ] \
        && die "The Rogue endpoint agent installs these hooks on this Mac; --managed is not needed."
      bridge="/Library/Rogue/claude-bridge"
      settings_dir="/Library/Application Support/ClaudeCode/managed-settings.d" ;;
    Linux)
      bridge="/opt/rogue/claude-bridge"
      settings_dir="/etc/claude-code/managed-settings.d" ;;
    *) die "--managed supports macOS and Linux." ;;
  esac

  asset="rogue-plugin-claude.tar.gz"
  url="$(release_asset_url "$asset")"
  tmp="$(mktemp -d)" || die "Could not create a temp dir."
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  note "Downloading plugin ${C_DIM}${asset}${C_RESET}"
  curl -fsSL --max-time 60 -o "$tmp/p.tar.gz" "$url" || die "Could not download $url"
  verify_release_asset "$asset" "$tmp/p.tar.gz" || die "Refusing to install $asset."
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/p.tar.gz" -C "$tmp/extract" || die "Could not extract $asset."
  src="$(find "$tmp/extract" -type d -path '*/plugins/rogue' | head -1)"
  [ -n "$src" ] && [ -f "$src/managed-settings.json" ] \
    || die "This plugin release has no managed-settings.json; pin a newer ROGUE_PLUGIN_VERSION."

  # No set -e here: every step checks itself, and the working bridge is replaced only by a
  # complete copy, since a partial one would silence every user's hooks.
  umask 022
  mkdir -p "$(dirname "$bridge")" || die "Could not create $(dirname "$bridge")."
  rm -rf "$bridge.new"
  cp -R "$src" "$bridge.new" && chown -R 0:0 "$bridge.new" \
    || { rm -rf "$bridge.new"; die "Could not copy the plugin to $bridge.new."; }
  rm -rf "$bridge"
  mv "$bridge.new" "$bridge" || die "Could not move $bridge.new to $bridge."
  ok "Hooks copied → ${C_DIM}$bridge${C_RESET}"

  # Claude Code refuses to start on an invalid managed file, so the drop-in appears only
  # complete, by rename. Claude Code ignores hidden files like the temp one.
  mkdir -p "$settings_dir" || die "Could not create $settings_dir."
  drop_in="$settings_dir/50-rogue-security.json"
  { render_managed_settings "$bridge/managed-settings.json" "$bridge" > "$settings_dir/.50-rogue-security.json.tmp" \
      && chmod 644 "$settings_dir/.50-rogue-security.json.tmp" \
      && mv "$settings_dir/.50-rogue-security.json.tmp" "$drop_in"; } \
    || { rm -f "$settings_dir/.50-rogue-security.json.tmp"; die "Could not write $drop_in."; }
  ok "Managed hooks registered → ${C_DIM}$drop_in${C_RESET}"

  [ -f "$MACHINE_ENV_FILE" ] \
    || warn "$MACHINE_ENV_FILE is missing; the hooks stay silent until it holds ROGUE_API_KEY (docs/deployment.md)."
  note "Run ${C_DIM}/status${C_RESET} in Claude Code: Setting sources should list Enterprise managed settings (drop-ins)."
}

usage() { sed -n '2,59p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'; }

parse_args() {
  while [ "$#" -gt 0 ]; do
    local arg="$1" val=""
    case "$arg" in
      --*=*) val="${arg#*=}"; arg="${arg%%=*}" ;;
    esac
    case "$arg" in
      --api-key)         [ -n "$val" ] || { val="$2"; shift; }; ROGUE_API_KEY="$val" ;;
      --actor-email)     [ -n "$val" ] || { val="$2"; shift; }; ROGUE_ACTOR_EMAIL="$val" ;;
      --actor-name)      [ -n "$val" ] || { val="$2"; shift; }; ROGUE_ACTOR_NAME="$val" ;;
      --plugin-repo)     [ -n "$val" ] || { val="$2"; shift; }; ROGUE_PLUGIN_REPO="$val" ;;
      --base-url)        [ -n "$val" ] || { val="$2"; shift; }; ROGUE_BASE_URL="$val"; trim_base_url; BASE_URL_EXPLICIT=1 ;;
      --claude)          WANT="$WANT claude" ;;
      --codex)           WANT="$WANT codex" ;;
      --cursor)          WANT="$WANT cursor" ;;
      --gemini)          WANT="$WANT gemini" ;;
      --copilot)         WANT="$WANT copilot" ;;
      --antigravity)     WANT="$WANT antigravity" ;;
      --muse)            WANT="$WANT muse" ;;
      --cortex)          WANT="$WANT cortex" ;;
      --kiro)            WANT="$WANT kiro" ;;
      --grok-build)      WANT="$WANT grok_build" ;;
      --pi)              WANT="$WANT pi" ;;
      --opencode)        WANT="$WANT opencode" ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      --no-statusline)   ROGUE_NO_STATUSLINE=1 ;;
      --managed)         MANAGED=1 ;;
      --status|--uninstall) [ -z "$PLUGIN_OP" ] || die "Use --status or --uninstall, not both."; PLUGIN_OP="$arg" ;;
      -h|--help)         usage; exit 0 ;;
      *)                 die "Unknown argument: $arg (try --help)" ;;
    esac
    shift
  done
}

# Kiro ships no `kiro` binary on PATH: the CLI is `kiro-cli`, the IDE is an app
# bundle on macOS, and both surfaces (Crew too) keep their state under ~/.kiro.
kiro_detected() { have_cmd kiro-cli || [ -d /Applications/Kiro.app ] || [ -d "$HOME/.kiro" ]; }
# Other tools ship a `cortex` binary, so only Cortex Code's own state directory (the
# CLI and Desktop share it) or the Desktop app bundle marks an install.
# Only Cortex Code's installer leaves cortex-version.txt beside the binary it links. Another
# tool's cortex can come first on PATH, so the installer's own link is checked too.
cortex_cli_installed() {
  local bin target
  for bin in "$(command -v cortex 2>/dev/null)" "$HOME/.local/bin/cortex"; do
    [ -n "$bin" ] || continue
    target="$(readlink "$bin" 2>/dev/null || echo "$bin")"
    case "$target" in /*) ;; *) target="$(dirname "$bin")/$target" ;; esac
    [ -f "$(dirname "$target")/cortex-version.txt" ] && return 0
  done
  return 1
}
# Other tools ship a `grok` (and use ~/.grok), so a `grok` on PATH counts only when it
# resolves into a .grok folder, where the Grok CLI installer puts it.
grok_build_detected() {
  local bin target g="${GROK_HOME:-$HOME/.grok}"
  # Grok Build desktop leaves a ~/.grok without the CLI.
  { [ -e "$g/bin/grok" ] || [ -f "$g/config.toml" ] || [ -f "$g/auth.json" ]; } && return 0
  bin="$(command -v grok 2>/dev/null)" || return 1
  target="$(readlink "$bin" 2>/dev/null || echo "$bin")"
  case "$target" in /*) ;; *) target="$(dirname "$bin")/$target" ;; esac
  case "$target" in */.grok/*) return 0 ;; esac
  return 1
}
# Pi keeps its settings in $PI_CODING_AGENT_DIR (default ~/.pi/agent) from its first run.
pi_detected() {
  local d="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
  case "$d" in "~") d="$HOME" ;; "~/"*) d="$HOME/${d#\~/}" ;; esac
  [ -d "$d" ] || have_cmd pi
}
# V1 ships `opencode`, V2 `opencode2`; the curl installer puts them in ~/.opencode/bin. The config folder or the
# Desktop app marks a desktop-only install. Same signals as the endpoint's Fleet detection.
opencode_detected() {
  have_cmd opencode || have_cmd opencode2 || [ -x "$HOME/.opencode/bin/opencode" ] || [ -x "$HOME/.opencode/bin/opencode2" ] \
    || [ -d "${OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}" ] \
    || [ -d /Applications/OpenCode.app ] || [ -d "$HOME/Applications/OpenCode.app" ]
}
cortex_detected() { [ -d "/Applications/Cortex Code.app" ] || [ -d "${CORTEX_HOME:-${SNOWFLAKE_HOME:-$HOME/.snowflake}/cortex}" ] || cortex_cli_installed; }

# ── Native bridge ─────────────────────────────────────────────────────────────
# Installs ~/.rogue/bin/rogue-hook now, from the rogue-hook.json pin of a plugin this run
# installed, so the first hook event already runs it. Every plugin of a release carries the same
# pin, so the first one whose installer makes an attempt will do. Non-fatal: when it fails, the
# hooks install it on their own.

# The plugin roots this run installed, one per line.
NATIVE_ROOTS=""
native_root() { [ -n "$1" ] && [ -d "$1" ] && NATIVE_ROOTS="${NATIVE_ROOTS}$1
"; return 0; }
# A plugin CLI's cache keeps a directory per version; the install just wrote the newest. Claude Code
# writes .orphaned_at into a version it replaced, which can leave that directory the newest.
newest_dir() {
  local d
  while IFS= read -r d; do
    d="${d%/}"
    [ -n "$d" ] || continue
    [ -e "$d/.orphaned_at" ] || { printf '%s\n' "$d"; return 0; }
  done <<EOF_DIRS
$(ls -td "$1"/*/ 2>/dev/null)
EOF_DIRS
}

install_native_bridge() {
  local root outcome
  outcome="$(mktemp)" || return 0
  while IFS= read -r root; do
    [ -n "$root" ] && [ -f "$root/rogue-hook.json" ] || continue
    : > "$outcome"
    if [ -r "$root/scripts/native-bridge-install.sh" ]; then
      ROGUE_NATIVE_BRIDGE_RETRY=0 ROGUE_NATIVE_BRIDGE_OUTCOME="$outcome" \
        sh "$root/scripts/native-bridge-install.sh" "$root" </dev/null
    elif [ -r "$root/scripts/native-bridge-install.mjs" ] && have_cmd node; then
      ROGUE_NATIVE_BRIDGE_RETRY=0 ROGUE_NATIVE_BRIDGE_OUTCOME="$outcome" \
        node "$root/scripts/native-bridge-install.mjs" "$root" </dev/null
    else
      continue
    fi
    # An installer that stopped before an attempt (another holds the lock) writes no outcome.
    if [ -s "$outcome" ] || [ -x "$HOME/.rogue/bin/rogue-hook" ]; then break; fi
  done <<ROOTS
$NATIVE_ROOTS
ROOTS
  if [ -x "$HOME/.rogue/bin/rogue-hook" ]; then
    ok "Native bridge → ${C_DIM}$HOME/.rogue/bin/rogue-hook${C_RESET}"
  elif grep -q 'not served to this organization' "$outcome"; then
    :
  elif [ -s "$outcome" ]; then
    warn "The native bridge was not installed ($(sed 's/;.*//' "$outcome")); the hooks retry on their own."
  fi
  rm -f "$outcome"
}

# ── Dispatch: detect installed agents, install for each ───────────────────────
main() {
  parse_args "$@"

  if [ -n "$PLUGIN_OP" ]; then
    [ "$WANT" = " opencode" ] || die "$PLUGIN_OP works with --opencode only."
    if [ "$MANAGED" = 1 ]; then install_opencode --managed "$PLUGIN_OP" || exit 1
    else install_opencode "$PLUGIN_OP" || exit 1; fi
    return
  fi

  if [ "$MANAGED" = 1 ]; then
    case "$WANT" in *grok_build*) install_grok_build --managed || die "Grok CLI managed hooks were not installed." ;; esac
    case "$WANT" in *opencode*) install_opencode --managed || die "OpenCode managed hooks were not installed." ;; esac
    case "$WANT" in ""|*claude*) install_claude_managed ;; esac
    return
  fi

  if [ -n "$WANT" ]; then
    # Explicit selection (--claude/--codex/--cursor): install exactly these. A CLI
    # agent still needs its binary (can't add a marketplace without it); Cursor is a
    # plain file copy, so it installs regardless of detection.
    agents="$WANT"
    for a in $agents; do
      case "$a" in
        claude) have_cmd claude || die "--claude requested but the 'claude' CLI is not on PATH. Install Claude Code (https://claude.com/code) first." ;;
        codex)  have_cmd codex  || die "--codex requested but the 'codex' CLI is not on PATH. Install OpenAI Codex first." ;;
        cursor) : ;;
        gemini) have_cmd gemini || die "--gemini requested but the 'gemini' CLI is not on PATH. Install Gemini CLI (https://geminicli.com) first." ;;
        copilot) have_cmd copilot || die "--copilot requested but the 'copilot' CLI is not on PATH. Install GitHub Copilot CLI (https://github.com/github/copilot-cli) first." ;;
        antigravity)
          { have_cmd agy || [ -d "$HOME/.gemini/antigravity" ] || [ -d "$HOME/.gemini/antigravity-ide" ] || [ -d "$HOME/.gemini/antigravity-cli" ]; } \
            || die "--antigravity requested but no Antigravity install was detected (looked for: agy CLI, ~/.gemini/antigravity*). Install Google Antigravity first." ;;
        muse) have_cmd muse || die "Muse Code is not on PATH." ;;
        pi) pi_detected || die "--pi requested but no Pi install was detected (looked for: \$PI_CODING_AGENT_DIR or ~/.pi/agent, pi on PATH). Install Pi (https://pi.dev) first." ;;
        grok_build) grok_build_detected || die "--grok-build requested but no Grok CLI install was detected (looked for: \$GROK_HOME or ~/.grok, grok on PATH). Install the Grok CLI first." ;;
        opencode) opencode_detected || die "--opencode requested but no OpenCode install was detected (looked for: opencode or opencode2 on PATH, ~/.opencode/bin, ~/.config/opencode). Install OpenCode (https://opencode.ai) first." ;;
        cortex) cortex_detected || die "--cortex requested but no Cortex Code install was detected (looked for: Cortex Code.app, ~/.snowflake/cortex). Start Cortex Code once, then retry." ;;
        kiro)
          kiro_detected || die "--kiro requested but no Kiro install was detected (looked for: kiro-cli, /Applications/Kiro.app, ~/.kiro). Install Kiro (https://kiro.dev) first." ;;
      esac
    done
  else
    # Auto-detect every supported agent. claude/codex ship a CLI on PATH; Cursor's
    # `cursor` shell command is opt-in, so also accept the presence of ~/.cursor.
    # Antigravity has no `antigravity` binary on PATH — detect the `agy` CLI or its
    # data dirs under ~/.gemini (IDE and/or manual-CLI installs).
    agents=""
    have_cmd claude && agents="$agents claude"
    have_cmd codex  && agents="$agents codex"
    { have_cmd cursor || [ -d "$HOME/.cursor" ]; } && agents="$agents cursor"
    have_cmd gemini && agents="$agents gemini"
    have_cmd copilot && agents="$agents copilot"
    { have_cmd agy || [ -d "$HOME/.gemini/antigravity" ] || [ -d "$HOME/.gemini/antigravity-ide" ] || [ -d "$HOME/.gemini/antigravity-cli" ]; } && agents="$agents antigravity"
    kiro_detected && agents="$agents kiro"
    have_cmd muse && agents="$agents muse"
    cortex_detected && agents="$agents cortex"
    grok_build_detected && agents="$agents grok_build"
    pi_detected && agents="$agents pi"
    opencode_detected && agents="$agents opencode"
    [ -n "$agents" ] || die "No supported coding agent found (looked for: claude, codex, cursor, gemini, copilot, antigravity, kiro, muse, cortex code, grok cli, pi, opencode). Install Claude Code (https://claude.com/code), OpenAI Codex, Cursor (https://cursor.com), Gemini CLI (https://geminicli.com), GitHub Copilot CLI (https://github.com/github/copilot-cli), Google Antigravity, Kiro (https://kiro.dev), or OpenCode (https://opencode.ai) first."
  fi

  # Credentials once — every plugin reads the machine env file, else the shared ~/.rogue-env.
  configure_credentials

  local muse_failed=0 cortex_failed=0 grok_build_failed=0 pi_failed=0 opencode_failed=0
  for a in $agents; do
    case "$a" in
      claude)      install_claude ;;
      codex)       install_codex ;;
      cursor)      install_cursor ;;
      gemini)      install_gemini ;;
      copilot)     install_copilot ;;
      antigravity) install_antigravity ;;
      kiro)        install_kiro ;;
      muse)        install_muse || muse_failed=1 ;;
      # Auto-detected, a failed Cortex install only warns; an explicit --cortex fails the run.
      cortex)      install_cortex || { [ -n "$WANT" ] && cortex_failed=1; } ;;
      grok_build)  install_grok_build || { [ -n "$WANT" ] && grok_build_failed=1; } ;;
      pi)          install_pi || { [ -n "$WANT" ] && pi_failed=1; } ;;
      opencode)    install_opencode || { [ -n "$WANT" ] && opencode_failed=1; } ;;
    esac
  done

  install_native_bridge

  printf '\n' >&2
  if [ "$muse_failed" = 1 ]; then
    warn "Muse hooks were not installed. Other selected agents were processed; fix the Muse error and retry --muse."
    return 1
  fi
  if [ "$cortex_failed" = 1 ]; then
    warn "Cortex Code hooks were not installed. Other selected agents were processed; fix the Cortex Code error and retry --cortex."
    return 1
  fi
  if [ "$grok_build_failed" = 1 ]; then
    warn "Grok CLI hooks were not installed. Other selected agents were processed; fix the Grok CLI error and retry --grok-build."
    return 1
  fi
  if [ "$pi_failed" = 1 ]; then
    warn "Pi was not protected. Other selected agents were processed; fix the Pi error and retry --pi."
    return 1
  fi
  if [ "$opencode_failed" = 1 ]; then
    warn "OpenCode hooks were not installed. Other selected agents were processed; fix the OpenCode error and retry --opencode."
    return 1
  fi
  ok "Done. ${C_TEAL}Rogue Security${C_RESET} 🟢 (${agents# })"
  note "Open a new session in each agent, then run ${C_DIM}/rogue:status${C_RESET} to verify."
}

[ -n "${ROGUE_INSTALL_LIB_ONLY:-}" ] || main "$@"
